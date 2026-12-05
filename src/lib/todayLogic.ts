// Today and Always on: the types the backend sends (src-tauri/src/commands/
// today.rs, commands/always_on.rs) and the words the window shows. Pure (no
// Tauri imports) so `npm test` can load it. Words: docs/AUTO_RECORDING.md §4,
// §5.2, §11, §18.11.

export type ItemState = "planned" | "recording" | "recorded" | "missed" | "canceled";
export type Screens = "none" | "whole" | "window" | "ask";
export type RecordOn = "mac" | "iphone" | "watch";
export type Why = "rule" | "declined" | "recorded_before" | "call_link" | "picked" | "none";
export type MissReason = "busy_user" | "overlap" | "asleep" | "mic" | "model" | "start_failed";

/** One meeting of today's plan (`autorecord::PlanItem`). */
export interface PlanItem {
    id: string;
    sync_id: string;
    day: string;
    event_key: string;
    event_id: string | null;
    title: string;
    start_at: string;
    end_at: string;
    meeting_url: string | null;
    record: boolean;
    record_on: RecordOn;
    screens: Screens;
    why: Why;
    user_set: boolean;
    recording_kind: string | null;
    notebook: string | null;
    state: ItemState;
    reason: MissReason | null;
    meeting_id: string | null;
    modified_at: string;
}

export interface Attendee {
    email: string;
    name: string | null;
}

/** What the Today card shows (`commands::today::TodayView`). */
export interface TodayView {
    day: string;
    enabled: boolean;
    items: PlanItem[];
    /** "+N more in your calendar" */
    more: number;
    /** `CALENDAR_DENIED: …` / `CALENDAR_ERROR: …` when the calendar couldn't be read just now */
    error: string | null;
    /** The other attendees of each item's event, by item id */
    people?: Record<string, Attendee[]>;
    /** Today syncs with an iPhone (E2): Record on offers the other devices */
    paired?: boolean;
    /** Items whose Meeting window wasn't found, so the whole screen was used */
    window_not_found?: string[];
}

/** A standing rule (`autorecord::Rule`). */
export interface Rule {
    id: string;
    sync_id: string;
    kind: "series" | "person" | "call_link";
    value: string;
    label: string;
    action: "always" | "never";
    record_on: RecordOn;
    screens: Screens;
    created_at: string;
    modified_at: string;
}

export interface RuleInput {
    kind: Rule["kind"];
    value: string;
    action: Rule["action"];
    label?: string;
}

export interface InstalledApp {
    name: string;
    /** The default browser, listed for Google Meet */
    for_meet: boolean;
}

export type AlwaysOnState = "off" | "starting" | "listening" | "yielded" | "paused";
export type PauseReason = "owner" | "battery" | "quiet_hours" | "disk" | "mic" | "couldnt_save";

/** What the Always on card and Settings show (`commands::always_on::AlwaysOnView`). */
export interface AlwaysOnView {
    enabled: boolean;
    notice_accepted: boolean;
    state: AlwaysOnState;
    reason: PauseReason | null;
    /** The card's text for the reason ("Paused: battery low") */
    label: string | null;
    conversation: string | null;
    conversation_started: string | null;
    waiting_lines: number;
    /** When Pause for 1 hour ends (RFC 3339), while the owner's pause runs */
    paused_until?: string | null;
    quiet_hours: string;
    keep: string;
    not_removed: number;
}

export interface KeepResult {
    keep: string;
    removed: number;
    failed: number;
    waiting: boolean;
}

export type LoginStatus = "not_registered" | "enabled" | "requires_approval" | "not_found";

export interface DaySource {
    meeting_id: string;
    title: string;
    started_at: string;
    duration_seconds: number;
    started_by: string | null;
}

/** A day's Your day (`day_notes::DayNote`). */
export interface DayNote {
    day: string;
    markdown: string | null;
    created_at: string;
    removed: boolean;
    sources: DaySource[];
}

// ── Words ───────────────────────────────────────────────────────────────

/** The two notices (§5.6). Buttons: Continue / Not now. */
export const TODAY_NOTICE =
    "noFriction will start recording the meetings you pick, by itself, when they start. In California and some other places everyone in a conversation has to agree to be recorded. Tell people you're recording; noFriction reminds you every time it starts.";
export const ALWAYS_ON_NOTICE =
    "Always on keeps the microphone on and writes down everything it hears, including people who aren't in a meeting with you. Turn it off where recording isn't allowed, and tell people nearby.";
export const DEFAULT_RECORDING_NOTICE = "This meeting is recorded and transcribed with noFriction.";
export const MAX_RECORDING_NOTICE = 280;
export const YOUR_DAY_REMOVED = "Your day was removed because a recording changed. Make again.";
export const SCREENS_OFF = "Screens are off: Screen Recording isn't allowed";
/** §11: Meeting window wasn't found in 2 minutes (or went away), so the whole screen was captured */
export const WINDOW_NOT_FOUND = "Meeting window not found, used the whole screen";

/** Why an item is ticked (or not). */
export function whyLabel(why: Why): string {
    switch (why) {
        case "rule":
            return "Your rule";
        case "declined":
            return "You declined";
        case "recorded_before":
            return "Recorded before";
        case "call_link":
            return "Has a call link";
        case "picked":
            return "You picked it";
        default:
            return "";
    }
}

const startMs = (i: PlanItem) => Date.parse(i.start_at);
const endMs = (i: PlanItem) => Date.parse(i.end_at);

/** Why a Missed item didn't record (§11). `overlap` names the meeting that was recording. */
export function missedReason(item: PlanItem, items: PlanItem[] = []): string {
    switch (item.reason) {
        case "busy_user":
            return "You were recording";
        case "overlap": {
            const other = items.find(
                (o) =>
                    o.id !== item.id &&
                    (o.state === "recording" || o.state === "recorded") &&
                    startMs(o) < endMs(item) &&
                    startMs(item) < endMs(o),
            );
            return other ? `${other.title} was recording` : "Another meeting was recording";
        }
        case "asleep":
            return "The Mac was asleep";
        case "mic":
            return "Microphone access is off";
        case "model":
            return "Download the speech model";
        default:
            return "Couldn't start recording";
    }
}

const DEVICE: Record<RecordOn, string> = { mac: "your Mac", iphone: "iPhone", watch: "Apple Watch" };

/** "Records on iPhone": a ticked item another device records (Today sync, §5.4). */
export function recordsOnLabel(item: PlanItem): string {
    return item.state === "planned" && item.record && item.record_on !== "mac" ? `Records on ${DEVICE[item.record_on]}` : "";
}
/** The state line ("" while planned). */
export function stateLabel(item: PlanItem, items: PlanItem[] = []): string {
    switch (item.state) {
        case "recording":
            return "Recording now";
        case "recorded":
            return item.record_on === "mac" ? "Recorded" : `Recorded on ${DEVICE[item.record_on]}`;
        case "missed":
            return `Missed: ${missedReason(item, items)}`;
        case "canceled":
            return "Canceled";
        default:
            return "";
    }
}

/** The items by start time (then title), as the list shows them. */
export function sortItems(items: PlanItem[]): PlanItem[] {
    return items.slice().sort((a, b) => startMs(a) - startMs(b) || a.title.localeCompare(b.title));
}

export function moreLine(more: number): string | null {
    return more > 0 ? `+${more} more in your calendar` : null;
}

/** "9:00 AM" in the Mac's time zone. */
export function timeLabel(iso: string): string {
    return new Date(iso).toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit", hour12: true });
}

/** "9:00 – 9:30 AM" / "11:30 AM – 12:15 PM". */
export function timeRange(startIso: string, endIso: string): string {
    const a = timeLabel(startIso);
    const b = timeLabel(endIso);
    const [at, ap] = a.split(" ");
    const [, bp] = b.split(" ");
    return ap === bp ? `${at} – ${b}` : `${a} – ${b}`;
}

/** The card's headline under "Today": "4 meetings · 1 recording now · 1 to go". */
export function todaySummary(items: PlanItem[]): string {
    const live = items.filter((i) => i.state !== "canceled");
    if (live.length === 0) return "Nothing on your calendar today";
    const now = live.filter((i) => i.state === "recording").length;
    const toGo = live.filter((i) => i.record && i.state === "planned").length;
    const parts = [`${live.length} ${live.length === 1 ? "meeting" : "meetings"}`];
    if (now > 0) parts.push(`${now} recording now`);
    if (toGo > 0) parts.push(`${toGo} to go`);
    return parts.join(" · ");
}

/** The backend's error code: "CALENDAR_DENIED: …" → "CALENDAR_DENIED". */
export function errorCode(e: unknown): string {
    const s = e instanceof Error ? e.message : String(e ?? "");
    const m = /^\s*([A-Z][A-Z_]+):/.exec(s);
    return m ? m[1] : "";
}

/** The text after the code ("MODEL_MISSING: download it" → "download it"). */
export function errorText(e: unknown): string {
    const s = e instanceof Error ? e.message : String(e ?? "");
    return s.replace(/^\s*[A-Z][A-Z_]+:\s*/, "");
}

/** The Today card's error line (§11). */
export function todayErrorLine(error: string | null | undefined): { text: string; settings: boolean } | null {
    if (!error) return null;
    const code = errorCode(error);
    if (code === "CALENDAR_DENIED") return { text: "noFriction can't read your calendar", settings: true };
    if (code === "CALENDAR_ERROR") return { text: "Couldn't read your calendar. Try again", settings: false };
    return { text: errorText(error) || "Couldn't read your calendar. Try again", settings: false };
}

/** The Always on card's status line (§18.11). */
export function alwaysOnLine(v: AlwaysOnView): string {
    switch (v.state) {
        case "starting":
            return "Starting…";
        case "listening":
            return "Listening";
        case "yielded":
            return "Paused while a recording runs. Listens again after.";
        case "paused":
            if (v.reason === "owner" && v.paused_until) return `Paused until ${timeLabel(v.paused_until)}`;
            return v.label ?? "Paused";
        default:
            return "Off";
    }
}

const PAUSED_BECAUSE: Record<PauseReason, string> = {
    owner: "",
    battery: "battery low",
    quiet_hours: "quiet hours",
    disk: "the disk is almost full",
    mic: "the microphone is unavailable",
    couldnt_save: "lines couldn't be saved",
};

/** The Record screen's idle headline while Always on is on (null: the usual one). */
export function alwaysOnHeadline(v: AlwaysOnView | null | undefined): string | null {
    if (!v || !v.enabled || v.state === "off") return null;
    if (v.state === "listening") return "Always on is listening";
    if (v.state !== "paused") return null;
    if (v.reason === "owner" || !v.reason) {
        return v.paused_until ? `Always on is paused until ${timeLabel(v.paused_until)}` : "Always on is paused";
    }
    return `Always on is paused: ${PAUSED_BECAUSE[v.reason]}`;
}

/** What Turning Always on said, for the card (§11). */
export function alwaysOnError(e: unknown): { text: string; download: boolean; notice: boolean } {
    const code = errorCode(e);
    if (code === "MODEL_MISSING") return { text: "Always on needs the speech model. Download it to start.", download: true, notice: false };
    if (code === "MIC_DENIED") return { text: "Microphone access is off. Allow it in System Settings → Privacy & Security → Microphone.", download: false, notice: false };
    if (code === "NOTICE_REQUIRED") return { text: "", download: false, notice: true };
    return { text: errorText(e) || "Always on didn't start", download: false, notice: false };
}

// ── Quiet hours ─────────────────────────────────────────────────────────

export const DEFAULT_QUIET_HOURS = "21:00-07:00";

/** "21:00-07:00" → ["21:00", "07:00"]; "off" or anything else → null. */
export function parseQuietHours(value: string | null | undefined): [string, string] | null {
    const m = /^([01]\d|2[0-3]):([0-5]\d)-([01]\d|2[0-3]):([0-5]\d)$/.exec((value ?? "").trim());
    if (!m) return null;
    const a = `${m[1]}:${m[2]}`;
    const b = `${m[3]}:${m[4]}`;
    return a === b ? null : [a, b];
}

/** "21:00" → "9:00 PM". */
export function clockLabel(hhmm: string): string {
    const [h, m] = hhmm.split(":").map(Number);
    const hour = h % 12 === 0 ? 12 : h % 12;
    return `${hour}:${String(m).padStart(2, "0")} ${h < 12 ? "AM" : "PM"}`;
}

/** "Off" / "9:00 PM to 7:00 AM". */
export function quietHoursText(value: string | null | undefined): string {
    const q = parseQuietHours(value);
    return q ? `${clockLabel(q[0])} to ${clockLabel(q[1])}` : "Off";
}

// ── Keep Always on for ──────────────────────────────────────────────────

/** The default: never chosen (D10, amended 2026-12-04). */
export const DEFAULT_KEEP = "unused_90";

export const KEEP_CHOICES: readonly { value: string; label: string }[] = [
    { value: "unused_90", label: "90 days if unused" },
    { value: "forever", label: "Forever" },
    { value: "365", label: "1 year" },
    { value: "90", label: "90 days" },
    { value: "30", label: "30 days" },
    { value: "7", label: "7 days" },
];

export function keepLabel(value: string): string {
    return KEEP_CHOICES.find((k) => k.value === value)?.label ?? "90 days if unused";
}

/** The confirmation before a shorter Keep Always on for deletes (§5.5). */
export function keepConfirm(value: string, count: number): string {
    const older =
        value === DEFAULT_KEEP
            ? "older than 90 days that you never opened, marked, typed a note into or used in Your day"
            : `older than ${keepLabel(value).toLowerCase()}`;
    const what = count === 1 ? "1 Always on recording" : `${count} Always on recordings`;
    if (count === 0) return `Always on recordings ${older} will be deleted from now on. Nothing is that old yet.`;
    return `Delete ${what} ${older}? This can't be undone. If you sync with your iPhone, it deletes them too.`;
}

// ── Recordings ──────────────────────────────────────────────────────────

/** "3 h 10 min" / "45 min" / "1 h". */
export function hoursMinutes(seconds: number): string {
    const mins = Math.max(0, Math.round(seconds / 60));
    const h = Math.floor(mins / 60);
    const m = mins % 60;
    if (h === 0) return `${m} min`;
    return m === 0 ? `${h} h` : `${h} h ${m} min`;
}

interface Startable {
    started_by?: string | null;
    duration_seconds?: number | null;
}

export const isAlwaysOn = (m: Startable) => m.started_by === "always_on";

/** A day's recordings, its Always on conversations apart (so they don't push meetings off the list). */
export function splitAlwaysOn<M extends Startable>(meetings: M[]): { others: M[]; alwaysOn: M[] } {
    return { others: meetings.filter((m) => !isAlwaysOn(m)), alwaysOn: meetings.filter(isAlwaysOn) };
}

/** "Always on · 6 conversations · 3 h 10 min". */
export function alwaysOnGroupLine(conversations: Startable[]): string {
    const n = conversations.length;
    const secs = conversations.reduce((s, c) => s + (c.duration_seconds ?? 0), 0);
    return `Always on · ${n} ${n === 1 ? "conversation" : "conversations"} · ${hoursMinutes(secs)}`;
}

/** The recording's detail line addition. */
export function startedByLine(startedBy: string | null | undefined): string | null {
    return startedBy === "today" ? "Recorded by itself (Today)" : null;
}

/** "Meeting apps on this Mac: Zoom, Microsoft Teams, Safari (for Google Meet)". */
export function meetingAppsLine(apps: InstalledApp[]): string {
    if (apps.length === 0) return "No meeting apps found on this Mac";
    return `Meeting apps on this Mac: ${apps.map((a) => (a.for_meet ? `${a.name} (for Google Meet)` : a.name)).join(", ")}`;
}

// ── Your day ────────────────────────────────────────────────────────────

/** Make Your day is offered on days with 2+ recordings or any Always on conversation (E3, amended 2026-12-04). */
export function offersYourDay(meetings: Startable[]): boolean {
    return meetings.length >= 2 || meetings.some(isAlwaysOn);
}

/** "Made from 12 of 15 recordings (the longest 40 are used)", only past the cap. */
export function madeFromLine(used: number, total: number): string | null {
    return total > used ? `Made from ${used} of ${total} recordings (the longest 40 are used)` : null;
}

/** The meeting a Your day link opens: `recording:<id>`. */
export function recordingLink(href: string): string | null {
    const m = /^recording:([A-Za-z0-9-]+)$/.exec(href);
    return m ? m[1] : null;
}

/** The local day of a moment, `YYYY-MM-DD`. */
export function localDay(d: Date): string {
    return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
}

/** Your day's failure line (§11); null when a dialog (paywall, AI setup, consent) says it instead. */
export function yourDayError(e: unknown): string | null {
    const code = errorCode(e);
    switch (code) {
        case "PRO_REQUIRED":
        case "CONSENT_REQUIRED":
            return null;
        case "NO_RECORDINGS":
            return "No recordings this day";
        case "SOURCE_CHANGED":
            return "A recording changed while Your day was being made. Make again.";
        case "ALREADY_MAKING":
            return "Your day is already being made.";
        case "NO_NOTES":
            return "Couldn't make Your day: none of the day's recordings has anything to make notes from.";
        default:
            return `Couldn't make Your day: ${errorText(e) || "something went wrong"}`;
    }
}

// ── Rules ───────────────────────────────────────────────────────────────

/** A rule as Settings lists it: "Always record · Design review". */
export function ruleLine(r: Rule): string {
    const action = r.action === "always" ? "Always record" : "Never record";
    switch (r.kind) {
        case "series":
            return `${action} this series: ${r.label}`;
        case "person":
            return `${action} meetings with ${r.label}`;
        default:
            return `${action} meetings with a call link`;
    }
}

/** The series value a rule takes: the external id inside `x:<id>@<minute>`, else the event id. */
export function seriesValue(item: PlanItem): string | null {
    const m = /^x:(.+)@[^@]+$/.exec(item.event_key);
    return m ? m[1] : item.event_id;
}

/** Record on with Today sync (§5.4); only the device named records it. */
export const RECORD_ON_CHOICES: readonly { value: RecordOn; label: string }[] = [
    { value: "mac", label: "This Mac" },
    { value: "iphone", label: "iPhone" },
    { value: "watch", label: "Apple Watch" },
];
export const SCREENS_CHOICES: readonly { value: Screens; label: string }[] = [
    { value: "none", label: "None" },
    { value: "whole", label: "Whole screen" },
    { value: "window", label: "Meeting window" },
];
