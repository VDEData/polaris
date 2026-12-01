// Every two minutes: for each phone, the alerts whose times are now, against TfL, and for a
// while after a time ends, any disruption told until it has ended. Nothing is fetched when
// nobody is travelling or waiting to hear. The evening before, planned works on tomorrow's trips,
// and a look four weeks ahead for strikes (hourly once one told is two days off).

import { canPush, platform, send, type PushEnv } from "./deliver.ts";
import { loadLineMaps } from "./linemap.ts";
import { hash, issuesFor, issuesInRanges, linesToPlace, troubled, type LineMaps } from "./match.ts";
import { follow, following, forget, MAX_RETRIES, place, plannedStep, step, type AlertState, type Context, type DeviceState, type Ways } from "./policy.ts";
import { clearPush, endsQuietly, issuesPush, plannedPush, strikeChangedPush, strikeOffPush, strikePush, type Push } from "./push.ts";
import { activeWindows, dateKey, during, eachWay, localTime, PLANNED_CHECK_AT, travelRanges } from "./schedule.ts";
import { dayAhead, listedStrikes, STRIKE_DAYS_AHEAD, STRIKE_RECHECK, STRIKE_RETRY, strikeLines, strikeLive, strikeReminders, strikeSoon, strikeStep, withChanged, withReminded, withTold, without } from "./strikes.ts";
import { answeredLines, fetchTfL, lineStatusURL, parseLineStatuses, parseStationDisruptions, stationDisruptionsURL, type LineStatus, type StationDisruption } from "./tfl.ts";
import type { Alert, Device, Direction } from "./types.ts";

export interface Env extends PushEnv {
  APP_TOKEN?: string;
  TFL_APP_KEY?: string;
  /** How many phones may register (a var; default 100). */
  MAX_DEVICES?: string | number;
  /** Local runs only: where recorded TfL answers are served. */
  TFL_BASE?: string;
}

interface Row {
  token: string;
  environment: Device["environment"];
  time_zone: string;
  alerts: string;
  state: string;
}

export const emptyState = (): DeviceState => ({ alerts: {}, planned: {} });

export async function loadDevices(env: Env): Promise<(Device & { state: DeviceState })[]> {
  const { results } = await env.DB.prepare("SELECT token, environment, time_zone, alerts, state FROM devices").all<Row>();
  // One row that can't be read is skipped (and logged, without its token); the rest still run.
  return results.flatMap((r) => {
    try {
      return [{
        token: r.token,
        environment: r.environment,
        timeZone: r.time_zone,
        alerts: JSON.parse(r.alerts) as Alert[],
        state: { ...emptyState(), ...(JSON.parse(r.state) as Partial<DeviceState>) },
      }];
    } catch (error) {
      console.error("device row unreadable, skipped", String(error).slice(0, 200));
      return [];
    }
  });
}

export async function runChecks(env: Env, now = Date.now()): Promise<{ devices: number; checked: number; sent: number }> {
  const devices = await loadDevices(env);
  // Without the push key, key ID, team and topic (for an Android phone, the Firebase service
  // account) nothing can be sent to a phone, so nothing is judged for it: a disruption marked
  // told that no phone heard about would never be told. Phones on the other service still run.
  const reachable = devices.filter((d) => canPush(env, platform(d.token)));
  if (reachable.length < devices.length) {
    if (devices.some((d) => platform(d.token) === "apns") && !canPush(env, "apns")) console.error("pushes not configured: set APNS_KEY, APNS_KEY_ID, APNS_TEAM_ID and APNS_TOPIC");
    // A server run for iPhones only may never set this: said once an hour, not every run.
    if (devices.some((d) => platform(d.token) === "fcm") && !canPush(env, "fcm") && new Date(now).getUTCMinutes() < 2) console.error("Android pushes not configured: set FCM_SERVICE_ACCOUNT");
  }
  if (!reachable.length) return { devices: devices.length, checked: 0, sent: 0 };
  const work = reachable.flatMap((device) => {
    try {
      return [plan(device)];
    } catch (error) {
      console.error("device can't be planned, skipped", String(error).slice(0, 200));
      return [];
    }
  });
  function plan(device: Device & { state: DeviceState }) {
    const local = localTime(now, device.timeZone);
    return {
      device,
      // Each alert as ridden now: the way of the time you're in (overlapping times that
      // disagree are both ways).
      live: device.alerts.flatMap((a) => {
        const windows = activeWindows(a, now, device.timeZone);
        return windows.length ? [{ alert: during(a, windows), base: a }] : [];
      }),
      // Outside its times, an alert with a disruption told and not yet ended: only that is
      // followed, every way its times go, and only the lines and stations it was on.
      // An ended notice still owed a retry is tried once following has stopped, too.
      follow: device.alerts
        .filter((a) => !activeWindows(a, now, device.timeZone).length && (following(device.state.alerts[a.id], now) || !!device.state.retries?.[`${a.id}:ended`]))
        .map((a) => ({ alert: during(a), base: a })),
      planned: local.minutes >= PLANNED_CHECK_AT && device.state.plannedOn !== dateKey(local),
      // Strikes: once an evening, and hourly while one told starts within two days or TfL has
      // stopped listing one. A minute's grace, as cron runs come a few seconds off their mark.
      // After a look TfL failed to answer, the next waits a quarter of an hour.
      strikes: strikeLines(device.alerts).length > 0
        && now - (device.state.strikesTried ?? 0) >= STRIKE_RETRY - 60_000
        && ((local.minutes >= PLANNED_CHECK_AT && device.state.strikesOn !== dateKey(local))
          || (strikeSoon(device.state.strikes, now) && now - (device.state.strikesAt ?? 0) >= STRIKE_RECHECK - 60_000)),
      // Tomorrow's strike reminder comes from memory: owed whatever TfL does this run.
      remind: strikeReminders(device.state.strikes ?? {}, device.alerts, device.timeZone, now).length > 0,
      today: dateKey(local),
    };
  }
  const live = work.flatMap((w) => w.live.map((l) => l.alert));
  const plannedAlerts = work.filter((w) => w.planned).flatMap((w) => w.device.alerts);
  // A followed alert: all its lines (still the one request, and enough to know whether all is
  // well again), and station notices only if it was told about a station.
  const followed = work.flatMap((w) => w.follow.map((f) => f.alert));
  const followedLines = followed.flatMap((a) => a.segments.map((s) => s.line.id));
  const followedStops = work.flatMap((w) => w.follow.map((f) => f.alert).filter((a) => Object.keys(w.device.state.alerts[a.id]?.said ?? {}).some((s) => s.startsWith("stop:"))));
  if (!live.length && !plannedAlerts.length && !followed.length && !work.some((w) => w.strikes || w.remind)) return { devices: devices.length, checked: 0, sent: 0 };

  const lineIds = [...live.flatMap((a) => a.segments.map((s) => s.line.id)), ...followedLines];
  const stopAlerts = [...live, ...plannedAlerts, ...followedStops];
  let lines: LineStatus[] = [], stations: StationDisruption[] = [];
  try {
    [lines, stations] = await Promise.all([
      lineIds.length ? fetchTfL(lineStatusURL(lineIds), 60, env.TFL_APP_KEY).then(parseLineStatuses) : [],
      stopAlerts.length ? fetchTfL(stationDisruptionsURL(stopAlerts.flatMap((a) => a.segments.map((s) => s.mode))), 60, env.TFL_APP_KEY).then(parseStationDisruptions) : [],
    ]);
  } catch (error) {
    console.error("TfL unavailable", String(error));
    // Nothing can be judged without TfL, but a strike reminder needs nothing from it.
    let sent = 0;
    for (const { device, remind, today } of work) {
      if (!remind) continue;
      try {
        sent += await checkDevice(device, [], [], false, false, true, today);
      } catch (failure) {
        console.error("device check failed", String(failure).slice(0, 200));
      }
    }
    return { devices: devices.length, checked: 0, sent };
  }

  // Only when TfL names a section in words, or says one way only: the line's stations in order.
  // Each way an alert's times go, too: which ways a disruption is on decides what's news.
  const ridden = [...live, ...work.flatMap((w) => w.live.flatMap((l) => eachWay(l.base))), ...followed];
  const maps = await loadLineMaps(linesToPlace(ridden, lines, stations), env.TFL_APP_KEY, now);

  let sent = 0;
  for (const { device, live: active, follow: followedHere, planned, strikes, remind, today } of work) {
    if (!active.length && !planned && !followedHere.length && !strikes && !remind) continue;
    try {
      sent += await checkDevice(device, active, followedHere, planned, strikes, remind, today);
    } catch (error) {
      // One phone's failure (its state can't be written, say) is logged, without its token, and
      // the rest still run.
      console.error("device check failed", String(error).slice(0, 200));
    }
  }
  return { devices: devices.length, checked: live.length + followed.length, sent };

  async function checkDevice(device: Device & { state: DeviceState }, active: { alert: Alert; base: Alert }[], followedHere: { alert: Alert; base: Alert }[], planned: boolean, strikes: boolean, remind: boolean, today: string): Promise<number> {
    let sent = 0;
    const before = JSON.stringify(device.state);
    const state = device.state;
    const retries = { ...(state.retries ?? {}) };
    let gone = false;

    /** Sends one push and keeps what it decided only once it's done with: sent, or refused for
     * good (logged loudly), or failed for a passing reason too often. A passing failure keeps the
     * previous state for that alert alone, so only that push is tried again next run. */
    // Retries owed, by what they are for: an alert's disruption notice (its id), its ended
    // notice (id and ":ended"), or planned works. One no longer decided is no longer owed.
    const attempted = new Set<string>();
    const settled = (id: string) => {
      for (const key of [id, `${id}:ended`]) if (!attempted.has(key)) delete retries[key];
    };
    const deliver = async (key: string, push: Push, commit: () => void): Promise<boolean> => {
      attempted.add(key);
      const outcome = await attempt(env, device.token, device.environment, push, now);
      if (outcome === "gone") {
        gone = true;
        return false;
      }
      if (outcome === "sent") sent++;
      if (outcome === "retry" && (retries[key] ?? 0) + 1 < MAX_RETRIES) {
        retries[key] = (retries[key] ?? 0) + 1;
        return false;
      }
      if (outcome === "retry") console.error("push given up after retries", key);
      delete retries[key];
      commit();
      return true;
    };

    try {
      for (const { alert, base } of active) {
        if (gone) break;
        const issues = issuesFor(alert, lines, stations, { at: now }, maps);
        const ways = waysFor(alert, base, lines, stations, now, maps);
        const matched = new Set([...issues.map((i) => i.signature), ...(ways?.holds ? ways.on.keys() : [])]);
        const result = step(covered(state.alerts[alert.id], base, matched, lines), issues, now, ways, context(base, lineIds, lines, true));
        const loud = state.alerts[alert.id]?.endedLoud;
        const quiet = result.push?.kind === "clear" && endsQuietly(result.push, loud, now);
        const commit = () => void (state.alerts[alert.id] = withLoud({ ...result.state, matches: fingerprint(base) }, result.push?.kind === "clear" && !quiet ? now : loud, now));
        if (result.push?.kind === "issues") await deliver(alert.id, issuesPush(alert, result.push.issues, now), commit);
        else if (result.push?.kind === "clear") await deliver(`${alert.id}:ended`, clearPush(alert, result.push, now, quiet), commit);
        else commit();
        settled(alert.id);
      }
      for (const { alert, base } of followedHere) {
        if (gone) break;
        const issues = issuesFor(alert, lines, stations, { at: now }, maps);
        const result = follow(covered(state.alerts[alert.id], base, new Set(issues.map((i) => i.signature)), lines)!, issues, now, context(alert, lineIds, lines, followedStops.includes(alert)));
        const loud = state.alerts[alert.id]?.endedLoud;
        const quiet = result.push?.kind === "clear" && endsQuietly(result.push, loud, now);
        const commit = () => void (state.alerts[alert.id] = withLoud({ ...result.state, matches: fingerprint(base) }, result.push?.kind === "clear" && !quiet ? now : loud, now));
        if (result.push?.kind === "clear") await deliver(`${alert.id}:ended`, clearPush(alert, result.push, now, quiet), commit);
        else commit();
        settled(alert.id);
      }
      if (planned && !gone) {
        let allDone = true;
        const tomorrow = device.alerts.map((alert) => ({ alert, ranges: travelRanges(alert, now, device.timeZone, 2, true) })).filter((t) => t.ranges.length);
        if (tomorrow.length) {
          const all = tomorrow.flatMap((t) => t.ranges);
          const range = { from: Math.min(...all.map((r) => r.from)), to: Math.max(...all.map((r) => r.to)) };
          const ahead = parseLineStatuses(await fetchTfL(lineStatusURL(tomorrow.flatMap((t) => t.alert.segments.map((s) => s.line.id)), range), 900, env.TFL_APP_KEY));
          const more = linesToPlace(tomorrow.flatMap((t) => eachWay(t.alert)), ahead, stations).filter((id) => !maps.has(id));
          for (const [id, map] of await loadLineMaps(more, env.TFL_APP_KEY, now)) maps.set(id, map);
          for (const { alert, ranges } of tomorrow) {
            if (gone) break;
            const result = plannedStep(state.planned, alert.id, issuesInRanges(alert, ahead, stations, ranges, maps), now);
            const commit = () => void (state.planned = result.planned);
            if (result.fresh.length) allDone = (await deliver(`planned:${alert.id}`, plannedPush(alert, result.fresh, now), commit)) && allDone;
            else commit();
          }
        }
        // Tomorrow is settled only when every alert's planned works went out (or were given up on).
        if (allDone) state.plannedOn = today;
      }
      // Forget alerts the phone no longer has.
      for (const id of Object.keys(state.alerts)) if (!device.alerts.some((a) => a.id === id)) delete state.alerts[id];
    } catch (error) {
      console.error("check failed", String(error));
    }
    // Strikes stand apart: nothing above failing (TfL not answering for planned works, say)
    // skips them, and nothing failing here undoes what was decided above. The reminder is last
    // and needs nothing from TfL, so it goes whatever became of the look.
    if (strikes && !gone) {
      try {
        await checkStrikes();
      } catch (error) {
        console.error("strike check failed", String(error));
      }
    }
    if ((strikes || remind) && !gone) {
      try {
        await remindStrikes();
      } catch (error) {
        console.error("strike reminder failed", String(error));
      }
    }
    if (gone) {
      await env.DB.prepare("DELETE FROM devices WHERE token = ?1").bind(device.token).run();
      return sent;
    }
    if (state.strikes && !Object.keys(state.strikes).length) delete state.strikes;
    if (Object.keys(retries).length) state.retries = retries;
    else delete state.retries;
    if (JSON.stringify(state) !== before) {
      await env.DB.prepare("UPDATE devices SET state = ?1 WHERE token = ?2").bind(JSON.stringify(state), device.token).run();
    }
    return sent;

    /** The look ahead for strikes: one small request (no stations or routes) for every TfL line
     * on the phone's alerts, over whole days so phones with the same lines share the answer.
     * TfL failing leaves the look owed, to be tried again in a quarter of an hour, and nothing is
     * taken as called off. */
    async function checkStrikes(): Promise<void> {
      const DAY = 24 * 3600_000;
      const from = Math.floor(now / DAY) * DAY;
      let answer: unknown, answered = true;
      try {
        // Two days over: a phone's own days start and end either side of these.
        answer = await fetchTfL(lineStatusURL(strikeLines(device.alerts), { from, to: from + (STRIKE_DAYS_AHEAD + 2) * DAY }, false), 900, env.TFL_APP_KEY);
      } catch (error) {
        console.error("TfL unavailable for strikes", String(error));
        answered = false;
        state.strikesTried = now;
      }
      // Unanswered: no lines answered and nothing listed, so nothing is new and nothing is missed.
      const statuses = answered ? parseLineStatuses(answer) : [];
      const result = strikeStep(state.strikes ?? {}, { alerts: device.alerts, timeZone: device.timeZone, listed: listedStrikes(statuses, now), answered: answered ? answeredLines(answer) : new Set(), live: strikeLive(statuses) }, now);
      state.strikes = result.memory;
      const tomorrow = dayAhead(now, device.timeZone, 1).key;
      let done = true;
      if (result.fresh.length) {
        // All of it tomorrow: said as the reminder would say it.
        const days = [...new Set(result.fresh.flatMap((s) => s.memo.days))];
        const kind = days.length === 1 && days[0] === tomorrow ? "tomorrow" : "planned";
        done = (await deliver("strike:new", strikePush(kind, result.fresh, days, now), () => void (state.strikes = withTold(state.strikes ?? {}, result.fresh, tomorrow)))) && done;
      }
      if (result.changed.length && !gone) {
        done = (await deliver("strike:changed", strikeChangedPush(result.changed, now), () => void (state.strikes = withChanged(state.strikes ?? {}, result.changed)))) && done;
      }
      if (result.gone.length && !gone) {
        done = (await deliver("strike:off", strikeOffPush(result.gone, now), () => void (state.strikes = without(state.strikes ?? {}, result.gone)))) && done;
      }
      // Settled only when TfL answered and every notice went out (or was given up on): until
      // then the look is owed, and so is any push still to retry.
      if (!answered) return;
      for (const key of ["strike:new", "strike:changed", "strike:off"]) if (!attempted.has(key)) delete retries[key];
      if (!done || gone) return;
      delete state.strikesTried;
      state.strikesAt = now;
      if (localTime(now, device.timeZone).minutes >= PLANNED_CHECK_AT) state.strikesOn = today;
    }

    /** Tomorrow's strike reminder, from what the phone was told: no request to TfL. */
    async function remindStrikes(): Promise<void> {
      const due = strikeReminders(state.strikes ?? {}, device.alerts, device.timeZone, now);
      if (!due.length) {
        if (!attempted.has("strike:eve")) delete retries["strike:eve"];
        return;
      }
      const tomorrow = dayAhead(now, device.timeZone, 1).key;
      await deliver("strike:eve", strikePush("tomorrow", due, [tomorrow], now), () => void (state.strikes = withReminded(state.strikes ?? {}, due, tomorrow)));
    }
  }
}

/** What a check knows besides the alert's trouble: lines asked of TfL that its answer left out
 * (unknown, so nothing on them ends), and whether all is well on the alert's lines ("good
 * service again" only then, and only if station notices were asked for too). */
function context(alert: Alert, asked: string[], lines: LineStatus[], stationsAsked: boolean): Context {
  const ids = alert.segments.map((s) => s.line.id);
  const unknown = new Set(ids.filter((id) => asked.includes(id) && !lines.some((l) => l.lineId === id)).map((id) => `line:${id}`));
  return { unknown, calm: stationsAsked && !troubled(ids, lines) };
}

/** Keeps when the last ended notice that sounded went out, for half an hour. */
function withLoud(state: AlertState, loud: number | undefined, now: number): AlertState {
  const { endedLoud: _, ...rest } = state;
  return loud !== undefined && now - loud < 31 * 60_000 ? { ...rest, endedLoud: loud } : rest;
}

/** What an alert matches: its stretches, its ways and its times' ways, minor delays. Not its
 * name or days. */
export function fingerprint(alert: Alert): string {
  return hash(JSON.stringify([alert.segments, alert.direction ?? "both", alert.windows, alert.minorDelays]));
}

/** Told trouble the alert no longer covers is settled quietly: a line taken off it, minor delays
 * turned off, or (after any edit to what it matches: its way, a time's way, its stations) what it
 * no longer matches now, `matched`. Not on a line the alert still covers that TfL shows with
 * nothing wrong: that has ended, and is told so. */
function covered(state: AlertState | undefined, alert: Alert, matched: ReadonlySet<string>, lines: LineStatus[]): AlertState | undefined {
  const edited = state?.matches !== undefined && state.matches !== fingerprint(alert);
  const lineIds = new Set(alert.segments.map((s) => s.line.id));
  const stops = new Set(alert.segments.flatMap((s) => [...s.stations, s.from?.id ?? "", s.to?.id ?? ""].flatMap((id) => id.split("|"))));
  return forget(state, (signature, severity) => {
    if (severity === "minor" && !alert.minorDelays) return false;
    const [kind, id] = signature.split(":");
    const good = kind === "line" && lineIds.has(id) && lines.some((l) => l.lineId === id) && !troubled([id], lines);
    // Still matched: itself, or something new (not itself told) in the same place.
    const still = matched.has(signature) || [...matched].some((m) => !(m in (state?.said ?? {})) && place(m) === place(signature));
    if (edited && !still && !good) return false;
    return kind === "line" ? lineIds.has(id) : kind === "stop" ? stops.has(id) : true;
  });
}

/** For an alert with any time going one way: the way ridden now, which ways each disruption on
 * the stretch is on, and how to read memory from before ways were kept. Nil for alerts that go
 * both ways at every time, which are judged as before. */
export function waysFor(alert: Alert, base: Alert, lines: LineStatus[], stations: StationDisruption[], now: number, maps: LineMaps): Ways | undefined {
  const going = eachWay(base).map((a) => a.direction!);
  if (!going.some((d) => d !== "both")) return undefined;
  const on = new Map<string, Direction[]>();
  for (const direction of ["out", "back"] as const) {
    for (const issue of issuesFor({ ...alert, direction }, lines, stations, { at: now }, maps)) on.set(issue.signature, [...(on.get(issue.signature) ?? []), direction]);
  }
  const way = alert.direction ?? "both";
  return {
    way,
    on,
    holds: way !== "both" && going.some((d) => d !== way),
    told: base.direction === "out" || base.direction === "back" ? [base.direction] : ["out", "back"],
  };
}

/** One push: sent; the phone is gone; worth trying again (APNs or FCM busy or rate limited, a
 * network failure, an expired provider or access token it has just dropped); or refused for good
 * (bad topic, payload, key), which is logged loudly and not retried. */
async function attempt(env: Env, token: string, environment: Device["environment"], push: Push, now: number): Promise<"sent" | "gone" | "retry" | "refused"> {
  try {
    const result = await send(env, token, environment, push, now);
    if (result.gone) {
      console.log("device gone", result.reason);
      return "gone";
    }
    if (result.status === 200) return "sent";
    const service = platform(token) === "apns" ? "APNs" : "FCM";
    if (result.status === 429 || result.status >= 500 || result.reason === "ExpiredProviderToken" || result.retry) {
      console.error(`${service} busy, will retry`, result.status, result.reason);
      return "retry";
    }
    console.error(`${service} REFUSED for good: check the push setup`, result.status, result.reason);
    return "refused";
  } catch (error) {
    console.error("push failed, will retry", String(error));
    return "retry";
  }
}
