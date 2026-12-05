// Run with `npm test` (node's test runner, TZ=UTC; Node strips the types).
import { test } from "node:test";
import assert from "node:assert/strict";
import {
    ALWAYS_ON_NOTICE,
    TODAY_NOTICE,
    alwaysOnError,
    alwaysOnGroupLine,
    alwaysOnHeadline,
    alwaysOnLine,
    clockLabel,
    errorCode,
    hoursMinutes,
    KEEP_CHOICES,
    keepConfirm,
    keepLabel,
    localDay,
    madeFromLine,
    meetingAppsLine,
    missedReason,
    moreLine,
    offersYourDay,
    parseQuietHours,
    quietHoursText,
    recordingLink,
    ruleLine,
    seriesValue,
    sortItems,
    splitAlwaysOn,
    startedByLine,
    stateLabel,
    recordsOnLabel,
    RECORD_ON_CHOICES,
    timeLabel,
    timeRange,
    todayErrorLine,
    todaySummary,
    whyLabel,
    yourDayError,
    type AlwaysOnView,
    type PlanItem,
    type Rule,
} from "./todayLogic.ts";

const item = (id: string, start: string, end: string, extra: Partial<PlanItem> = {}): PlanItem => ({
    id,
    sync_id: `s-${id}`,
    day: "2026-12-03",
    event_key: `x:EXT-${id}@2026-12-03T${start}Z`,
    event_id: `EV-${id}`,
    title: `Meeting ${id}`,
    start_at: `2026-12-03T${start}:00Z`,
    end_at: `2026-12-03T${end}:00Z`,
    meeting_url: null,
    record: true,
    record_on: "mac",
    screens: "none",
    why: "none",
    user_set: false,
    recording_kind: null,
    notebook: null,
    state: "planned",
    reason: null,
    meeting_id: null,
    modified_at: "2026-12-03T08:00:00Z",
    ...extra,
});

test("why an item is ticked uses the spec's words (§4)", () => {
    assert.equal(whyLabel("rule"), "Your rule");
    assert.equal(whyLabel("declined"), "You declined");
    assert.equal(whyLabel("recorded_before"), "Recorded before");
    assert.equal(whyLabel("call_link"), "Has a call link");
    assert.equal(whyLabel("picked"), "You picked it");
    assert.equal(whyLabel("none"), "");
});

test("a ticked item another device records says so (§5.4)", () => {
    const p = item("p", "09:00", "10:00");
    assert.equal(recordsOnLabel(p), "");
    assert.equal(recordsOnLabel({ ...p, record_on: "iphone" }), "Records on iPhone");
    assert.equal(recordsOnLabel({ ...p, record_on: "watch", record: false }), "");
    assert.equal(recordsOnLabel({ ...p, record_on: "watch", state: "recorded" }), "");
    assert.deepEqual(RECORD_ON_CHOICES.map((c) => c.value), ["mac", "iphone", "watch"]);
});

test("states and Missed reasons (§5.2, §11)", () => {
    const a = item("a", "09:00", "10:00", { state: "recorded", title: "Design review" });
    const b = item("b", "09:30", "10:30", { state: "missed", reason: "overlap" });
    assert.equal(stateLabel(item("p", "09:00", "10:00")), "");
    assert.equal(stateLabel(item("r", "09:00", "10:00", { state: "recording" })), "Recording now");
    assert.equal(stateLabel(a), "Recorded");
    assert.equal(stateLabel({ ...a, record_on: "iphone" }), "Recorded on iPhone");
    assert.equal(stateLabel({ ...a, record_on: "watch" }), "Recorded on Apple Watch");
    assert.equal(stateLabel(item("c", "09:00", "10:00", { state: "canceled" })), "Canceled");
    assert.equal(stateLabel(b, [a, b]), "Missed: Design review was recording");
    assert.equal(missedReason(b, [b]), "Another meeting was recording");
    const why = (reason: PlanItem["reason"]) => missedReason(item("m", "09:00", "10:00", { state: "missed", reason }));
    assert.equal(why("busy_user"), "You were recording");
    assert.equal(why("asleep"), "The Mac was asleep");
    assert.equal(why("mic"), "Microphone access is off");
    assert.equal(why("model"), "Download the speech model");
    assert.equal(why("start_failed"), "Couldn't start recording");
    // A meeting that only touches the missed one's end didn't overlap it
    const later = item("l", "10:30", "11:00", { state: "recorded", title: "Later" });
    assert.equal(missedReason(b, [later, b]), "Another meeting was recording");
});

test("the list is sorted by start, then title", () => {
    const list = sortItems([
        item("c", "14:00", "15:00"),
        item("b", "09:00", "10:00", { title: "Zed" }),
        item("a", "09:00", "10:00", { title: "Alpha" }),
    ]);
    assert.deepEqual(list.map((i) => i.id), ["a", "b", "c"]);
});

test("+N more and the summary", () => {
    assert.equal(moreLine(0), null);
    assert.equal(moreLine(3), "+3 more in your calendar");
    assert.equal(todaySummary([]), "Nothing on your calendar today");
    assert.equal(
        todaySummary([
            item("a", "09:00", "10:00"),
            item("b", "11:00", "12:00", { record: false }),
            item("c", "13:00", "14:00", { state: "recording" }),
            item("d", "15:00", "16:00", { state: "canceled" }),
            item("e", "07:00", "08:00", { state: "recorded" }),
        ]),
        "4 meetings · 1 recording now · 1 to go",
    );
    assert.equal(todaySummary([item("a", "09:00", "10:00", { record: false })]), "1 meeting");
    assert.equal(todaySummary([item("a", "09:00", "10:00"), item("b", "11:00", "12:00")]), "2 meetings · 2 to go");
    assert.equal(todaySummary([item("a", "09:00", "10:00", { state: "recording" })]), "1 meeting · 1 recording now");
});

test("times (TZ=UTC in tests)", () => {
    assert.equal(timeLabel("2026-12-03T09:05:00Z"), "9:05 AM");
    assert.equal(timeRange("2026-12-03T09:00:00Z", "2026-12-03T09:30:00Z"), "9:00 – 9:30 AM");
    assert.equal(timeRange("2026-12-03T11:30:00Z", "2026-12-03T12:15:00Z"), "11:30 AM – 12:15 PM");
});

test("errors: the code, and the calendar's words (§11)", () => {
    assert.equal(errorCode("CALENDAR_DENIED: noFriction can't read your calendar"), "CALENDAR_DENIED");
    assert.equal(errorCode(new Error("MODEL_MISSING: no model")), "MODEL_MISSING");
    assert.equal(errorCode("something else"), "");
    assert.deepEqual(todayErrorLine("CALENDAR_DENIED: noFriction can't read your calendar"), {
        text: "noFriction can't read your calendar",
        settings: true,
    });
    assert.deepEqual(todayErrorLine("CALENDAR_ERROR: Couldn't read your calendar (timeout)"), {
        text: "Couldn't read your calendar. Try again",
        settings: false,
    });
    assert.equal(todayErrorLine(null), null);
});

test("the Always on card's line and start errors", () => {
    const v = (state: AlwaysOnView["state"], label: string | null = null): AlwaysOnView => ({
        enabled: true,
        notice_accepted: true,
        state,
        reason: null,
        label,
        conversation: null,
        conversation_started: null,
        waiting_lines: 0,
        quiet_hours: "off",
        keep: "forever",
        not_removed: 0,
    });
    assert.equal(alwaysOnLine(v("starting")), "Starting…");
    assert.equal(alwaysOnLine(v("listening")), "Listening");
    assert.equal(alwaysOnLine(v("paused", "Paused: battery low")), "Paused: battery low");
    assert.equal(alwaysOnLine(v("off")), "Off");
    assert.equal(alwaysOnLine(v("yielded")), "Paused while a recording runs. Listens again after.");
    const until = "2026-12-03T11:20:00Z";
    const owner = { ...v("paused", "Paused"), reason: "owner" as const, paused_until: until };
    assert.equal(alwaysOnLine(owner), `Paused until ${timeLabel(until)}`);
    assert.equal(alwaysOnLine({ ...owner, paused_until: null }), "Paused");
    // The Record screen's headline
    assert.equal(alwaysOnHeadline(null), null);
    assert.equal(alwaysOnHeadline({ ...v("off"), enabled: false }), null);
    assert.equal(alwaysOnHeadline(v("starting")), null);
    assert.equal(alwaysOnHeadline(v("listening")), "Always on is listening");
    assert.equal(alwaysOnHeadline(owner), "Always on is paused until 11:20 AM");
    assert.equal(alwaysOnHeadline({ ...owner, paused_until: null }), "Always on is paused");
    const paused = (reason: AlwaysOnView["reason"]) => alwaysOnHeadline({ ...v("paused"), reason });
    assert.equal(paused("battery"), "Always on is paused: battery low");
    assert.equal(paused("quiet_hours"), "Always on is paused: quiet hours");
    assert.equal(paused("disk"), "Always on is paused: the disk is almost full");
    assert.equal(paused("mic"), "Always on is paused: the microphone is unavailable");
    assert.equal(paused("couldnt_save"), "Always on is paused: lines couldn't be saved");
    assert.equal(alwaysOnError("MODEL_MISSING: x").download, true);
    assert.equal(alwaysOnError("NOTICE_REQUIRED: x").notice, true);
    assert.match(alwaysOnError("MIC_DENIED: x").text, /^Microphone access is off/);
});

test("the notices never say Allow (§5.6)", () => {
    assert.doesNotMatch(TODAY_NOTICE, /\bAllow\b/);
    assert.doesNotMatch(ALWAYS_ON_NOTICE, /\bAllow\b/);
    assert.match(TODAY_NOTICE, /^noFriction will start recording the meetings you pick/);
    assert.match(ALWAYS_ON_NOTICE, /^Always on keeps the microphone on/);
});

test("quiet hours", () => {
    assert.deepEqual(parseQuietHours("21:00-07:00"), ["21:00", "07:00"]);
    assert.equal(parseQuietHours("off"), null);
    assert.equal(parseQuietHours("25:00-07:00"), null);
    assert.equal(parseQuietHours("07:00-07:00"), null);
    assert.equal(clockLabel("00:30"), "12:30 AM");
    assert.equal(clockLabel("12:00"), "12:00 PM");
    assert.equal(quietHoursText("21:00-07:00"), "9:00 PM to 7:00 AM");
    assert.equal(quietHoursText("off"), "Off");
});

test("Keep Always on for: labels and the confirmation with its count", () => {
    assert.equal(keepLabel("365"), "1 year");
    assert.equal(keepLabel("forever"), "Forever");
    assert.equal(keepLabel("unused_90"), "90 days if unused");
    assert.equal(keepLabel("nonsense"), "90 days if unused");
    assert.deepEqual(KEEP_CHOICES[0], { value: "unused_90", label: "90 days if unused" });
    assert.equal(
        keepConfirm("30", 12),
        "Delete 12 Always on recordings older than 30 days? This can't be undone. If you sync with your iPhone, it deletes them too.",
    );
    assert.match(keepConfirm("7", 1), /^Delete 1 Always on recording older than 7 days\?/);
    assert.match(keepConfirm("90", 0), /Nothing is that old yet/);
    assert.equal(
        keepConfirm("unused_90", 3),
        "Delete 3 Always on recordings older than 90 days that you never opened, marked, typed a note into or used in Your day? This can't be undone. If you sync with your iPhone, it deletes them too.",
    );
    assert.match(keepConfirm("unused_90", 1), /^Delete 1 Always on recording older than 90 days that you never opened/);
    assert.equal(
        keepConfirm("unused_90", 0),
        "Always on recordings older than 90 days that you never opened, marked, typed a note into or used in Your day will be deleted from now on. Nothing is that old yet.",
    );
});

test("Recordings: the Always on day group and the Today line (§6.8)", () => {
    const day = [
        { id: "1", started_by: "always_on", duration_seconds: 3600 },
        { id: "2", started_by: null, duration_seconds: 1800 },
        { id: "3", started_by: "always_on", duration_seconds: 7800 },
        { id: "4", started_by: "today", duration_seconds: 600 },
    ];
    const { others, alwaysOn } = splitAlwaysOn(day);
    assert.deepEqual(others.map((m) => m.id), ["2", "4"]);
    assert.equal(alwaysOnGroupLine(alwaysOn), "Always on · 2 conversations · 3 h 10 min");
    assert.equal(alwaysOnGroupLine([{ started_by: "always_on", duration_seconds: 2700 }]), "Always on · 1 conversation · 45 min");
    assert.equal(hoursMinutes(3600), "1 h");
    assert.equal(startedByLine("today"), "Recorded by itself (Today)");
    assert.equal(startedByLine("always_on"), null);
    assert.equal(startedByLine(null), null);
});

test("meeting apps on this Mac", () => {
    assert.equal(
        meetingAppsLine([
            { name: "Zoom", for_meet: false },
            { name: "Microsoft Teams", for_meet: false },
            { name: "Safari", for_meet: true },
        ]),
        "Meeting apps on this Mac: Zoom, Microsoft Teams, Safari (for Google Meet)",
    );
    assert.equal(meetingAppsLine([]), "No meeting apps found on this Mac");
});

test("Your day: links, the cap line, the day and its errors", () => {
    assert.equal(recordingLink("recording:9b2c-11"), "9b2c-11");
    assert.equal(recordingLink("https://example.com"), null);
    assert.equal(recordingLink("recording:../x"), null);
    assert.equal(madeFromLine(12, 12), null);
    assert.equal(madeFromLine(40, 55), "Made from 40 of 55 recordings (the longest 40 are used)");
    assert.equal(localDay(new Date("2026-12-03T23:59:00Z")), "2026-12-03");
    assert.equal(yourDayError("PRO_REQUIRED: AI is part of noFriction Pro."), null);
    assert.equal(yourDayError("NO_RECORDINGS: none"), "No recordings this day");
    assert.equal(yourDayError("SOURCE_CHANGED: x"), "A recording changed while Your day was being made. Make again.");
    assert.equal(yourDayError("AI_FAILED: The endpoint timed out"), "Couldn't make Your day: The endpoint timed out");
});

test("rules: what Settings lists and the series value", () => {
    const r = (kind: Rule["kind"], action: Rule["action"], label: string): Rule => ({
        id: "r",
        sync_id: "s",
        kind,
        value: "",
        label,
        action,
        record_on: "mac",
        screens: "none",
        created_at: "",
        modified_at: "",
    });
    assert.equal(ruleLine(r("series", "always", "Design review")), "Always record this series: Design review");
    assert.equal(ruleLine(r("person", "never", "Dana")), "Never record meetings with Dana");
    assert.equal(ruleLine(r("call_link", "always", "Meetings with a call link")), "Always record meetings with a call link");
    assert.equal(seriesValue(item("a", "09:00", "10:00")), "EXT-a");
    assert.equal(seriesValue(item("a", "09:00", "10:00", { event_key: "l:EV-a@2026-12-03T09:00Z" })), "EV-a");
});
test("Make Your day only where it has something to do (E3, amended)", () => {
    assert.equal(offersYourDay([]), false);
    assert.equal(offersYourDay([{ started_by: null }]), false);
    assert.equal(offersYourDay([{ started_by: "today" }]), false);
    assert.equal(offersYourDay([{ started_by: "always_on" }]), true);
    assert.equal(offersYourDay([{ started_by: null }, { started_by: "today" }]), true);
});
