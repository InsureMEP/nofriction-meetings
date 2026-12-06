// A mocked Tauri backend for the film harness: answers every command the
// Mac app's screens call (src/lib/tauri.ts and friends) from the fictional
// demo data in mock-data.ts, keeps a small event bus for listen/emit, and
// simulates a live recording (transcript lines streaming in, screen
// captures, live insights) when recording starts.
//
// Unknown commands are logged as "[mock] unhandled" and answered with null.

import { mockConvertFileSrc, mockIPC, mockWindows } from "@tauri-apps/api/mocks";
import { DEMO_MEETINGS, LIVE_SCRIPTS, RECENT_NOTEBOOKS, type DemoMeeting, type Kind,
    LIVE_NOTES,
    LIVE_NOTE_DETAIL,
} from "./mock-data";
// The fictional pairing code for Settings → Sync (encodes PAIRING_LINK below)
import pairingQrSvg from "./pairing-qr.svg?raw";
// A lesson set made by Make lesson from "BIO 101: Cell Biology": produced by
// the real generate → validate pipeline with demo answers (docs/LESSONS.md §13)
import demoLessonSet from "./lesson-demo/set.json";
import demoLesson1 from "./lesson-demo/lesson-l1.json";
import demoLesson2 from "./lesson-demo/lesson-l2.json";

type Args = Record<string, any> | undefined;

// ── Harness flags (URL parameters, see harness.ts) ──────────────────────
//   ?setup=1  first run: nothing allowed yet, the speech model downloading
//   ?pro=0    not subscribed: AI calls fail with PRO_REQUIRED (the paywall)
//   ?ai=none  no AI set up yet
//   ?stream=slow|hold|off  how a chat answer arrives (default: streamed fast)
//   ?match=1  the newest recording's row offers to be named after an event
//   ?people=N a recording's calendar event with N other people (default 3;
//             10 is the big-invite case); ?people=none no event matched;
//             ?people=solo an event with nobody else on it
const flags = new URLSearchParams(location.search);
const FIRST_RUN = flags.get("setup") === "1";
let isPro = flags.get("pro") !== "0";
/** Make lesson has made the demo course (?lessons=1 starts with it) */
let lessonsMade = flags.get("lessons") === "1";
const AI_NONE = flags.get("ai") === "none";
// ?ai=openai: the ChatGPT card saved with a key, not yet allowed (the
// consent dialog names api.openai.com on the first AI action)
const AI_OPENAI = flags.get("ai") === "openai";
let openaiConsent = false;
// ?upnext=routine | calendar | call: something is starting (the Up next card)
const UP_NEXT = flags.get("upnext");
// ?today=4: Plan today from my calendar is on, with four meetings (recorded,
// recording, planned with a call link, missed); ?today=0 on with none
const TODAY_N = flags.has("today") ? Math.max(0, Number(flags.get("today")) || 0) : null;
// ?alwayson=1: Always on is listening (lines stream in), with three of
// today's conversations in Recordings → Always on
const ALWAYS_ON = flags.get("alwayson") === "1";

const PRODUCTS = [
    { id: "com.nofriction.meetings.pro.monthly", displayName: "Pro Monthly", description: "AI notes, summaries and reviews, monthly", displayPrice: "$0.99", period: "1 month", periodUnit: "month", periodValue: 1, introOffer: "1 week free" },
    { id: "com.nofriction.meetings.pro.yearly", displayName: "Pro Yearly", description: "AI notes, summaries and reviews, yearly", displayPrice: "$5.99", period: "1 year", periodUnit: "year", periodValue: 1, introOffer: "1 week free" },
];
const entitlement = () =>
    isPro
        ? { isPro: true, productId: "com.nofriction.meetings.pro.yearly", expiration: new Date(Date.now() + 200 * 86_400_000).toISOString(), willRenew: true, loaded: true }
        : { isPro: false, productId: null, expiration: null, willRenew: null, loaded: true };

// ── Clock helpers ───────────────────────────────────────────────────────

const ms = (clock: string): number => {
    const parts = clock.split(":").map(Number);
    return parts.length === 3 ? ((parts[0] * 60 + parts[1]) * 60 + parts[2]) * 1000 : (parts[0] * 60 + parts[1]) * 1000;
};

function startOf(m: DemoMeeting): Date {
    const d = new Date();
    d.setDate(d.getDate() - m.daysAgo);
    const [h, min] = m.startTime.split(":").map(Number);
    d.setHours(h, min, 0, 0);
    return d;
}

// ── Stored state (mutable: marks and recordings change while filming) ──

interface MeetingRow {
    id: string;
    title: string;
    started_at: string;
    ended_at: string | null;
    duration_seconds: number | null;
    calendar_event_id: null;
    planned_minutes: number | null;
    class_name: string | null;
    recording_kind: Kind;
    /** null = the owner; "today", "up_next", "always_on" */
    started_by?: string | null;
}

interface Marker {
    id: string;
    meeting_id: string;
    ts: string;
    kind: "important" | "question" | "test" | "note";
    note: string | null;
    created_at: string;
    offset_ms: number;
}

/** What the notes wrote under each typed note (meeting_notes.note_details) */
const noteDetails = new Map<string, string>();
/** Notes made in the harness (a recording that stopped, Make notes) */
const madeNotes = new Map<string, NonNullable<DemoMeeting["notes"]>>();
/** Recordings whose notes are being made, with what the run is doing */
const notesRuns = new Map<string, string>();
/** What Fill in the blanks wrote, by recording (meeting_notes/fill.rs `Filled` as JSON) */
const filledNotes = new Map<string, string>();
/** Ticked items on the notebook page: "meetingId:key" */
const doneItems = new Set<string>();
const settingsStore = new Map<string, string>();

const meetings: MeetingRow[] = [];
const markers: Marker[] = [];
const demoById = new Map<string, DemoMeeting>();

for (const m of DEMO_MEETINGS) {
    demoById.set(m.id, m);
    const start = startOf(m);
    const dur = Math.round(m.durationMin * 60);
    meetings.push({
        id: m.id,
        title: m.title,
        started_at: start.toISOString(),
        ended_at: new Date(start.getTime() + dur * 1000).toISOString(),
        duration_seconds: dur,
        calendar_event_id: null,
        planned_minutes: m.plannedMinutes,
        class_name: m.notebook,
        recording_kind: m.kind,
    });
    (m.markers ?? []).forEach((k, i) => {
        const off = ms(k.at);
        markers.push({
            id: `${m.id}-mk${i + 1}`,
            meeting_id: m.id,
            ts: new Date(start.getTime() + off).toISOString(),
            kind: k.kind,
            note: k.note,
            created_at: new Date(start.getTime() + off).toISOString(),
            offset_ms: off,
        });
        if (k.kind === "note" && k.detail) noteDetails.set(`${m.id}-mk${i + 1}`, k.detail);
    });
}

const meetingById = (id: string) => meetings.find((m) => m.id === id) ?? null;

// ── Frames (getFrameThumbnail returns base64 JPEG) ──────────────────────

const base64Cache = new Map<string, Promise<string>>();
function imageBase64(url: string): Promise<string> {
    let p = base64Cache.get(url);
    if (!p) {
        p = fetch(url)
            .then((r) => {
                if (!r.ok) throw new Error(`${url}: ${r.status}`);
                return r.blob();
            })
            .then(
                (b) =>
                    new Promise<string>((resolve, reject) => {
                        const fr = new FileReader();
                        fr.onload = () => resolve(String(fr.result).split(",")[1] ?? "");
                        fr.onerror = () => reject(fr.error);
                        fr.readAsDataURL(b);
                    }),
            );
        base64Cache.set(url, p);
    }
    return p;
}

/** Frame ids are "<meetingId>::<image>" so the image is known from the id. */
const frameId = (meetingId: string, image: string, n: number) => `${meetingId}::${image}::${n}`;
const imageOfFrame = (id: string) => id.split("::")[1];

// ── Live recording simulation ───────────────────────────────────────────

interface LiveLine {
    id: string;
    speaker: string;
    text: string;
    at: number; // epoch ms
}

interface Live {
    id: string;
    kind: Kind;
    startedAt: number;
    /** When the simulation really started (startedAt minus any backdate) */
    realStart: number;
    deadline: number | null;
    plannedMinutes: number | null;
    lines: LiveLine[];
    frames: { id: string; image: string; at: number }[];
    timers: number[];
    stopped: boolean;
    warned?: boolean;
}

let live: Live | null = null;
let liveCount = 0;

/** Pacing, adjustable from the capture script (window.__harness.pace) */
export const pace = {
    /** First line this long after the start (ms) */
    firstLineMs: 1400,
    /** Time a line takes to "be spoken": interim steps then final (ms) */
    lineMs: 2000,
    /** Pause before the next line (ms) */
    gapMs: 450,
    /** A new screen capture every N ms */
    frameEveryMs: 5200,
};

const timedStatus = () =>
    live && !live.stopped
        ? {
              meetingId: live.id,
              startedAt: new Date(live.startedAt).toISOString(),
              plannedMinutes: live.plannedMinutes,
              deadline: live.deadline ? new Date(live.deadline).toISOString() : null,
              remainingSeconds: live.deadline ? Math.max(0, Math.round((live.deadline - Date.now()) / 1000)) : null,
              warned: !!live.warned,
          }
        : null;

function startLive(plan: { recordingKind?: Kind; duration?: string; notebook?: string | null } | null, opts: { prefill?: number; backdateSec?: number } = {}) {
    stopLive();
    const kind: Kind = plan?.recordingKind ?? "meeting";
    const script = LIVE_SCRIPTS[kind];
    const backdate = (opts.backdateSec ?? 0) * 1000;
    const startedAt = Date.now() - backdate;
    const minutes = plan?.duration && plan.duration !== "none" ? Number(plan.duration) : null;
    const id = `live-${++liveCount}`;
    live = {
        id,
        kind,
        startedAt,
        realStart: Date.now(),
        deadline: minutes ? startedAt + minutes * 60_000 : null,
        plannedMinutes: minutes,
        lines: [],
        frames: [],
        timers: [],
        stopped: false,
    };
    const notebook = plan?.notebook ?? (kind === "class" ? "BIO 101" : kind === "meeting" ? "Acme project" : null);
    meetings.unshift({
        id,
        title: script.title,
        started_at: new Date(startedAt).toISOString(),
        ended_at: null,
        duration_seconds: null,
        calendar_event_id: null,
        planned_minutes: minutes,
        class_name: notebook,
        recording_kind: kind,
    });

    const L = live;
    const later = (delay: number, fn: () => void) => L.timers.push(window.setTimeout(() => !L.stopped && fn(), delay));

    // Lines already spoken (a recording that has been running for a while)
    const prefill = Math.min(opts.prefill ?? 0, script.lines.length);
    const spacing = prefill > 0 ? Math.max(2500, Math.floor(backdate / (prefill + 1))) : 0;
    later(350, () => {
        for (let i = 0; i < prefill; i++) {
            const at = startedAt + spacing * (i + 1) - 1500;
            sayFinal(L, script.lines[i], at, `u${i}`);
        }
        // Screens captured so far
        const shots = Math.min(script.frames.length, prefill > 0 ? Math.max(1, Math.round(prefill / 2)) : 0);
        for (let i = 0; i < shots; i++) captureFrame(L, script.frames[i], startedAt + (i + 1) * spacing);
    });

    // The rest streams in at a speaking pace
    let t = (prefill > 0 ? 900 : pace.firstLineMs);
    for (let i = prefill; i < script.lines.length; i++) {
        const line = script.lines[i];
        const words = line.text.split(" ");
        const steps = [0.3, 0.6, 0.85].map((f) => Math.max(1, Math.ceil(words.length * f)));
        const stepMs = pace.lineMs / (steps.length + 1);
        steps.forEach((n, k) => later(t + k * stepMs, () => sayInterim(L, line, words.slice(0, n).join(" "), `u${i}`)));
        later(t + steps.length * stepMs, () => sayFinal(L, line, Date.now() - pace.lineMs * 0.75, `u${i}`));
        t += pace.lineMs + pace.gapMs;
    }

    // New screens while recording
    const firstShot = prefill > 0 ? Math.min(script.frames.length, Math.max(1, Math.round(prefill / 2))) : 0;
    let ft = prefill > 0 ? 2600 : 900;
    for (let i = firstShot; i < script.frames.length; i++) {
        const image = script.frames[i];
        later(ft, () => captureFrame(L, image, Date.now()));
        ft += pace.frameEveryMs;
    }
    return id;
}

function sayInterim(L: Live, line: { speaker: string }, text: string, utterance: string) {
    emitEvent("live_transcript", {
        text,
        is_final: false,
        confidence: 0.8,
        start: Date.now() / 1000,
        duration: 1,
        speaker: line.speaker,
        utterance_id: `${L.id}-${utterance}`,
    });
}

function sayFinal(L: Live, line: { speaker: string; text: string }, at: number, utterance: string) {
    L.lines.push({ id: String(9000 + L.lines.length), speaker: line.speaker, text: line.text, at });
    emitEvent("live_transcript", {
        text: line.text,
        is_final: true,
        confidence: 0.94,
        start: at / 1000,
        duration: 2,
        speaker: line.speaker,
        utterance_id: `${L.id}-${utterance}`,
    });
}

function captureFrame(L: Live, image: string, at: number) {
    const id = frameId(L.id, image, L.frames.length);
    L.frames.push({ id, image, at });
    emitEvent("frame_captured", {
        state_id: null,
        meeting_id: L.id,
        path: `/frames/${image}-thumb.jpg`,
        source: "display:1",
        label: "Main display",
        timestamp: new Date(at).toISOString(),
        manual: false,
    });
}

function stopLive() {
    if (!live) return;
    live.stopped = true;
    live.timers.forEach((t) => clearTimeout(t));
    const row = meetingById(live.id);
    if (row && !row.ended_at) {
        row.ended_at = new Date().toISOString();
        row.duration_seconds = Math.round((Date.now() - live.startedAt) / 1000);
    }
}

// ── Event bus (listen / unlisten / emit) ────────────────────────────────

const listeners = new Map<string, Set<number>>();

export function emitEvent(event: string, payload: unknown) {
    const internals = (window as any).__TAURI_INTERNALS__;
    for (const handler of [...(listeners.get(event) ?? [])]) {
        if (internals.callbacks?.has?.(handler)) internals.runCallback(handler, { event, id: handler, payload });
        else listeners.get(event)?.delete(handler);
    }
}

// ── Command handlers ────────────────────────────────────────────────────

const CAPABILITIES = {
    // The Mac App Store build: sandboxed, screenshots (no screen video), Pro gating
    flavor: "mas",
    sandboxed: true,
    video_recording: false,
    accessibility_capture: false,
    owner_infra: false,
    storekit: true,
    pro_gating: true,
    apple_intelligence: true,
    apple_intelligence_reason: "",
    version: "3.9.0",
    build: "47",
};

const AI_STATUS = {
    text: { provider: "apple", name: "Apple on-device", model: "Apple Intelligence", local: true, consent: true, state: "ready" },
    vision: null,
    text_ready: true,
    vision_ready: false,
    what_leaves: "Nothing leaves this Mac.",
};

// Settings → AI: Apple on-device in use, the custom endpoint empty (a fresh
// install). The preset cards are the backend's table (ai/providers.rs).
const AI_PROVIDERS = [
    { id: "apple", name: "Apple on-device", preset: null, protocol: "apple", base_url: null, key_url: "", key: "none", local: true, editable_url: false, configured: true, last4: null, consent: true, needs_consent: false, model: "Apple Intelligence", vision_model: null, models: [], active_text: true, active_vision: false },
    { id: "custom", name: "Custom (OpenAI-compatible)", preset: null, protocol: "openai", base_url: null, key_url: "", key: "optional", local: false, editable_url: true, configured: false, last4: null, consent: false, needs_consent: false, model: null, vision_model: null, models: [], active_text: false, active_vision: false },
];
const AI_PRESETS = [
    { id: "openrouter", name: "OpenRouter (every model)", base_url: "https://openrouter.ai/api/v1", default_model: "anthropic/claude-sonnet-5.5", model_hint: "openai/gpt-6-luna, google/gemini-4-argon, x-ai/grok-4.7", key_url: "https://openrouter.ai/keys", note: "One sign-in for ChatGPT, Claude, Gemini, Grok and more; billed by OpenRouter.", sign_in_url: "https://openrouter.ai/auth", key_exchange_url: "https://openrouter.ai/api/v1/auth/keys" },
    { id: "openai", name: "ChatGPT (OpenAI)", base_url: "https://api.openai.com/v1", default_model: "gpt-6-luna", model_hint: "gpt-6.1-sol, gpt-6-astra", key_url: "https://platform.openai.com/api-keys", note: "Your OpenAI API key; billed by OpenAI.", sign_in_url: "", key_exchange_url: "" },
    { id: "anthropic", name: "Anthropic (Claude)", base_url: "https://api.anthropic.com/v1", default_model: "claude-sonnet-5-5", model_hint: "claude-haiku-5-5, claude-opus-5-5", key_url: "https://platform.claude.com/settings/keys", note: "Your Claude API key; billed by Anthropic.", sign_in_url: "", key_exchange_url: "" },
    { id: "meta", name: "Muse (Meta)", base_url: "https://api.meta.ai/v1", default_model: "muse-spark-1.3", model_hint: "muse-spark-1.1", key_url: "https://dev.meta.ai", note: "Your Meta Model API key; billed by Meta.", sign_in_url: "", key_exchange_url: "" },
    { id: "xai", name: "Grok (xAI)", base_url: "https://api.x.ai/v1", default_model: "grok-4.7", model_hint: "grok-4.3", key_url: "https://console.x.ai", note: "Your xAI API key; billed by xAI.", sign_in_url: "", key_exchange_url: "" },
    { id: "mistral", name: "Mistral", base_url: "https://api.mistral.ai/v1", default_model: "mistral-large-latest", model_hint: "mistral-small-latest", key_url: "https://console.mistral.ai/api-keys", note: "Your Mistral API key; billed by Mistral.", sign_in_url: "", key_exchange_url: "" },
];

function timelineFor(id: string) {
    const row = meetingById(id);
    const demo = demoById.get(id);
    if (live && live.id === id) {
        return {
            meeting_id: id,
            meeting_title: row?.title ?? "",
            started_at: new Date(live.startedAt).toISOString(),
            duration_seconds: Math.round((Date.now() - live.startedAt) / 1000),
            frames: live.frames.map((f, i) => ({ id: f.id, frame_number: i + 1, timestamp_ms: f.at - live!.startedAt, thumbnail_path: null })),
            transcripts: live.lines.map((l) => ({
                id: l.id,
                timestamp_ms: l.at - live!.startedAt,
                text: l.text,
                speaker: l.speaker,
                is_final: true,
                duration_seconds: 2,
                end_ms: l.at - live!.startedAt + 2000,
            })),
            redactions: [],
        };
    }
    const lines = demo?.lines ?? [];
    const frames = demo?.frames ?? [];
    return {
        meeting_id: id,
        meeting_title: row?.title ?? "",
        started_at: row?.started_at,
        duration_seconds: row?.duration_seconds ?? 0,
        frames: frames.map((f, i) => ({
            id: frameId(id, f.image, i),
            frame_number: i + 1,
            timestamp_ms: ms(f.at),
            thumbnail_path: null,
            end_ms: i + 1 < frames.length ? ms(frames[i + 1].at) : (row?.duration_seconds ?? 0) * 1000,
        })),
        transcripts: lines.map((l, i) => {
            const at = ms(l.at);
            const next = i + 1 < lines.length ? ms(lines[i + 1].at) : at + 6000;
            const dur = Math.min(next - at, Math.max(3000, l.text.split(" ").length * 380));
            return { id: String(100 + i), timestamp_ms: at, text: l.text, speaker: l.speaker, is_final: true, duration_seconds: dur / 1000, end_ms: at + dur };
        }),
        redactions: [],
    };
}

const notesOf = (id: string) => madeNotes.get(id) ?? demoById.get(id)?.notes ?? null;

function notesFor(id: string) {
    const n = notesOf(id);
    if (!n) return null;
    const row = meetingById(id)!;
    const details = markers
        .filter((m) => m.meeting_id === id && m.kind === "note" && noteDetails.has(m.id))
        .map((m) => ({ marker_id: m.id, detail: noteDetails.get(m.id) }));
    return {
        id: `notes-${id}`,
        meeting_id: id,
        summary: n.summary,
        key_topics: JSON.stringify(n.key_topics),
        decisions: JSON.stringify(n.decisions),
        action_items: JSON.stringify(n.action_items),
        generated_at: row.ended_at ?? row.started_at,
        model_used: n.model_used,
        stale_after_edit: false,
        note_details: details.length ? JSON.stringify(details) : null,
        filled: filledNotes.get(id) ?? null,
    };
}

/** What a fill pass finds, by recording type (only a class gets background). */
const LIVE_FILLED: Record<string, { missed: { at_ms: number | null; text: string }[]; more: { about: string; detail: string; at_ms: number | null; background: boolean }[] }> = {
    class: {
        missed: [
            { at_ms: 9 * 60_000 + 20_000, text: "Cholesterol keeps the membrane fluid when it is cold and firm when it is warm." },
            { at_ms: 15 * 60_000 + 40_000, text: "On the exam: name the four parts of the membrane and what each one does." },
            { at_ms: 31 * 60_000 + 5_000, text: "Facilitated diffusion uses a channel protein but no energy." },
        ],
        more: [
            { about: "Sodium-potassium pump", detail: "It moves three sodium ions out and two potassium ions in for every ATP, which keeps the inside of the cell negative.", at_ms: 38 * 60_000, background: false },
            { about: "Osmosis", detail: "Water crosses a membrane toward the side with more dissolved solute, until the concentrations even out or pressure stops it.", at_ms: null, background: true },
        ],
    },
    meeting: {
        missed: [
            { at_ms: 6 * 60_000 + 10_000, text: "Marcus said the annual plan needs a monthly option before the pricing page changes." },
            { at_ms: 18 * 60_000 + 30_000, text: "Five beta teams, not ten: Dana can only support five in the first two weeks." },
        ],
        more: [{ about: "Onboarding test", detail: "The team chose a test over a survey because the last survey had eleven answers and none from new accounts.", at_ms: 17 * 60_000 + 45_000, background: false }],
    },
    personal: {
        missed: [{ at_ms: 2 * 60_000 + 15_000, text: "Take the second dose with food." }],
        more: [{ about: "Follow-up visit", detail: "Book it for three weeks from now, and bring the list of what changed.", at_ms: 4 * 60_000, background: false }],
    },
};

/** Fill in the blanks the way meeting_notes.rs reports it: progress, then done. */
function runFill(id: string): Promise<null> {
    const row = meetingById(id);
    if (!row || notesRuns.has(id)) return Promise.resolve(null);
    const filling = "Filling in the blanks…";
    const steps = [filling, `${filling} Reading the recording (1 of 2)…`, `${filling} Reading the recording (2 of 2)…`, `${filling} Finding what the notes are missing…`];
    notesRuns.set(id, filling);
    return new Promise((resolve) => {
        steps.forEach((label, i) =>
            window.setTimeout(() => {
                notesRuns.set(id, label);
                emitEvent("notes_progress", { meetingId: id, label, done: i, total: steps.length });
            }, i * NOTES_STEP_MS),
        );
        window.setTimeout(() => {
            filledNotes.set(id, JSON.stringify({ ...(LIVE_FILLED[row.recording_kind] ?? LIVE_FILLED.meeting), typed: {} }));
            notesRuns.delete(id);
            emitEvent("notes_done", { meetingId: id, ok: true });
            resolve(null);
        }, steps.length * NOTES_STEP_MS);
    });
}

/** How long each step of a notes run takes in the harness */
const NOTES_STEP_MS = 700;

/** Make the notes the way meeting_notes.rs reports it: progress, then done. */
function runNotes(id: string): Promise<null> {
    const row = meetingById(id);
    if (!row || notesRuns.has(id)) return Promise.resolve(null);
    const steps = ["Making notes…", "Reading the recording (1 of 2)…", "Reading the recording (2 of 2)…", "Writing the notes…"];
    return new Promise((resolve) => {
        steps.forEach((label, i) =>
            window.setTimeout(() => {
                notesRuns.set(id, label);
                emitEvent("notes_progress", { meetingId: id, label, done: i, total: steps.length });
            }, i * NOTES_STEP_MS),
        );
        window.setTimeout(() => {
            if (!demoById.get(id)?.notes) madeNotes.set(id, LIVE_NOTES[row.recording_kind]);
            for (const m of markers) {
                if (m.meeting_id === id && m.kind === "note" && !noteDetails.has(m.id)) noteDetails.set(m.id, LIVE_NOTE_DETAIL[row.recording_kind]);
            }
            notesRuns.delete(id);
            emitEvent("notes_done", { meetingId: id, ok: true });
            resolve(null);
        }, steps.length * NOTES_STEP_MS);
    });
}

// ── Read the screens (src-tauri/src/screen_reading.rs) ─────────────────

interface DemoScreen {
    state_id: string;
    ms: number;
    kind: string;
    app_name: string | null;
    /** What the AI reads from it; "" when it has nothing to keep */
    text: string;
    /** Never sent: it looks private (mail, messages, passwords, a terminal) */
    private?: boolean;
}

const DEMO_SCREENS: Record<string, DemoScreen[]> = {
    "m-bio-membrane": [
        { state_id: "scr-1", ms: 4 * 60_000, kind: "Slide", app_name: "Keynote", text: "Slide: The fluid mosaic model\n- The membrane is a phospholipid bilayer with proteins moving in it.\n- Cholesterol sits between the tails and steadies it.\nTerms:\n- Amphipathic: having a water-loving and a water-fearing end" },
        { state_id: "scr-2", ms: 16 * 60_000 + 5_000, kind: "Slide", app_name: "Keynote", text: "Slide: Four parts of the membrane\n- Phospholipids\n- Proteins\n- Cholesterol\n- Carbohydrate chains" },
        { state_id: "scr-3", ms: 24 * 60_000, kind: "Screen", app_name: null, text: "" },
        { state_id: "scr-mail", ms: 30 * 60_000, kind: "Screen", app_name: "Mail", text: "", private: true },
        { state_id: "scr-4", ms: 38 * 60_000 + 50_000, kind: "Slide", app_name: "Keynote", text: "Slide: The sodium-potassium pump\n- Three sodium ions out, two potassium ions in, one ATP used.\nExact wording: 3 Na+ out / 2 K+ in / 1 ATP" },
        { state_id: "scr-5", ms: 47 * 60_000 + 40_000, kind: "Photo", app_name: null, text: "Whiteboard: Week 7\n- Quiz on membranes next Wednesday.\n- Read chapter 7, sections 1 to 3." },
    ],
};
/**
 * A stand-in for the picture of a demo screen (the harness has no captured
 * frames): its kind and title drawn as a small slide. `convertFileSrc` is
 * the identity here, so a data URL is shown as it is.
 */
function demoPicture(kind: string, text: string): string {
    const title = (text.split("\n")[0].split(": ")[1] ?? kind).replace(/[<>&"]/g, "");
    const svg =
        `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 320 200">` +
        `<rect width="320" height="200" fill="#1c1c1e"/><rect x="20" y="24" width="120" height="10" rx="5" fill="#facc15"/>` +
        `<text x="20" y="72" font-family="-apple-system, Helvetica, sans-serif" font-size="18" font-weight="600" fill="#f5f5f5">${title}</text>` +
        `<rect x="20" y="96" width="250" height="8" rx="4" fill="#3a3a3c"/><rect x="20" y="116" width="210" height="8" rx="4" fill="#3a3a3c"/>` +
        `<rect x="20" y="136" width="230" height="8" rx="4" fill="#3a3a3c"/></svg>`;
    return `data:image/svg+xml;utf8,${encodeURIComponent(svg)}`;
}

const screensRead = new Map<string, Map<string, string>>();
/** Runs under way: set to true to stop before the next picture */
const screenRuns = new Map<string, { stop: boolean }>();
const SCREEN_STEP_MS = 600;
const SCREEN_HOST = "ai.example.com";
const SCREEN_MODEL = "vision-model";

function screenPlan(id: string) {
    const all = DEMO_SCREENS[id] ?? [];
    const readable = all.filter((s) => !s.private);
    const read = screensRead.get(id) ?? new Map<string, string>();
    const unread = readable.filter((s) => !read.has(s.state_id));
    const send = unread.slice(0, 12);
    const running = screenRuns.has(id);
    return {
        send: send.map(({ state_id, ms, kind, app_name, text }) => ({
            state_id,
            ms,
            kind,
            app_name,
            image_path: demoPicture(kind, text),
            whole_display: kind === "Screen" && !app_name,
            iphone_screen: false,
        })),
        total: readable.length,
        already: readable.length - unread.length,
        more: unread.length - send.length,
        left_out: all.length - readable.length,
        skipped: [...read.values()].filter((t) => !t).length,
        destination: !AI_NONE ? SCREEN_HOST : null,
        model: !AI_NONE ? SCREEN_MODEL : null,
        local: false,
        blocked: AI_NONE
            ? "Reading a screen needs a model that can read images. Choose one under Settings → AI → Screens."
            : running
              ? "This recording's screens are already being read."
              : send.length === 0 && readable.length > 0
                ? "Every screen of this recording has been read."
                : null,
        running,
    };
}

interface ScreensConfirmed {
    state_ids: string[];
    destination: string;
    model: string;
}

/** Like the app: exactly the confirmed ids, to the confirmed destination. */
function readScreens(id: string, confirmed: ScreensConfirmed) {
    const none = { read: 0, skipped: 0, gone: 0, failed: 0, stopped: null as string | null, stopped_at_ms: null as number | null, cancelled: false };
    const ids = [...new Set(confirmed?.state_ids ?? [])];
    if (ids.length === 0) return Promise.reject("No screens were chosen.");
    if (ids.length > 12) return Promise.reject("That is more screens than one click sends. Check the list again.");
    if (confirmed.destination !== SCREEN_HOST || confirmed.model !== SCREEN_MODEL) {
        return Promise.reject("Your AI settings changed since you looked, so nothing more was sent. Check the list again.");
    }
    if (screenRuns.has(id)) return Promise.reject("This recording's screens are already being read.");
    const all = DEMO_SCREENS[id] ?? [];
    const read = screensRead.get(id) ?? new Map<string, string>();
    screensRead.set(id, read);
    const run = { stop: false };
    screenRuns.set(id, run);
    return new Promise<typeof none>((resolve) => {
        const out = { ...none };
        const step = (i: number) => {
            emitEvent("screens_progress", { meetingId: id, done: i, total: ids.length });
            if (i >= ids.length || run.stop) {
                out.cancelled = run.stop && i < ids.length;
                screenRuns.delete(id);
                emitEvent("screens_progress", { meetingId: id, finished: true });
                resolve(out);
                return;
            }
            const screen = all.find((s) => s.state_id === ids[i]);
            window.setTimeout(() => {
                if (!screen || screen.private || read.has(screen.state_id)) {
                    out.gone += 1;
                } else {
                    read.set(screen.state_id, screen.text);
                    if (screen.text) out.read += 1;
                    else out.skipped += 1;
                }
                step(i + 1);
            }, SCREEN_STEP_MS);
        };
        step(0);
    });
}

function forgetScreenReading(id: string, stateId: string): boolean {
    return screensRead.get(id)?.delete(stateId) ?? false;
}

function forgetSkippedScreenReadings(id: string): number {
    const read = screensRead.get(id);
    if (!read) return 0;
    const empty = [...read.entries()].filter(([, t]) => !t).map(([k]) => k);
    empty.forEach((k) => read.delete(k));
    return empty.length;
}

function stopScreenReading(id: string): boolean {
    const run = screenRuns.get(id);
    if (run) run.stop = true;
    return !!run;
}

function screenReadings(id: string) {
    const read = screensRead.get(id) ?? new Map<string, string>();
    return (DEMO_SCREENS[id] ?? []).filter((s) => read.get(s.state_id)).map((s) => ({ state_id: s.state_id, ms: s.ms, text: read.get(s.state_id) }));
}

// ── The notebook page (src-tauri/src/notebook_page.rs) ──────────────────

const itemKey = (task: string) =>
    [...task.trim().toLowerCase().replace(/[.!;,:]+$/, "")].reduce((h, c) => (Math.imul(h, 31) + c.charCodeAt(0)) >>> 0, 7).toString(16).padStart(8, "0");

function notebookRecordings(notebook: string) {
    const n = notebook.trim().toLowerCase();
    return meetings
        .filter((m) => (m.class_name ?? "").toLowerCase() === n)
        .sort((a, b) => b.started_at.localeCompare(a.started_at));
}

function notebookOverview(notebook: string) {
    const recs = notebookRecordings(notebook);
    if (recs.length === 0) throw "No recordings in that notebook.";
    const third = (k: Kind) => (k === "class" ? "On the test" : k === "personal" ? "Remember" : "Follow up");
    const study = (id: string) => (demoById.get(id)?.study ?? {}) as { flashcards?: { cards: unknown[] }; quiz?: { questions: unknown[] } };
    return {
        name: recs[0].class_name,
        recording_kind: recs[0].recording_kind,
        total_seconds: recs.reduce((s, r) => s + (r.duration_seconds ?? 0), 0),
        recordings: recs.map((r) => ({
            id: r.id,
            title: r.title,
            started_at: r.started_at,
            duration_seconds: r.duration_seconds,
            recording_kind: r.recording_kind,
            has_notes: !!notesOf(r.id),
            has_guide: !!(study(r.id).flashcards || study(r.id).quiz),
        })),
        items: recs.flatMap((r) =>
            (notesOf(r.id)?.action_items ?? []).map((a) => ({
                meeting_id: r.id,
                meeting_title: r.title,
                started_at: r.started_at,
                key: itemKey(a.task),
                task: a.task,
                assignee: a.assignee ?? null,
                due: a.due_date ?? null,
                done: doneItems.has(`${r.id}:${itemKey(a.task)}`),
            })),
        ),
        marked: recs.flatMap((r) =>
            markers
                .filter((m) => m.meeting_id === r.id && (m.kind === "test" || m.kind === "question"))
                .sort((a, b) => a.offset_ms - b.offset_ms)
                .map((m) => ({
                    id: m.id,
                    meeting_id: r.id,
                    meeting_title: r.title,
                    started_at: r.started_at,
                    kind: m.kind,
                    label: m.kind === "question" ? "Question" : third(r.recording_kind),
                    note: m.note,
                    offset_ms: m.offset_ms,
                })),
        ),
        cards: recs.reduce((n, r) => n + (study(r.id).flashcards?.cards.length ?? 0), 0),
        questions: recs.reduce((n, r) => n + (study(r.id).quiz?.questions.length ?? 0), 0),
    };
}

function notebookReview(notebook: string) {
    const recs = notebookRecordings(notebook).reverse();
    const from = (r: MeetingRow) => ({ meeting_id: r.id, meeting_title: r.title });
    const study = (id: string) => (demoById.get(id)?.study ?? {}) as { flashcards?: { cards: object[] }; quiz?: { questions: object[] } };
    return {
        recordings: recs
            .filter((r) => study(r.id).flashcards || study(r.id).quiz)
            .map((r) => ({ id: r.id, title: r.title, started_at: r.started_at })),
        cards: recs.flatMap((r) => (study(r.id).flashcards?.cards ?? []).map((c) => ({ ...c, ...from(r) }))),
        questions: recs.flatMap((r) => (study(r.id).quiz?.questions ?? []).map((q) => ({ ...q, ...from(r) }))),
    };
}

// ── Today, Always on, Your day (src-tauri/src/commands/today.rs, always_on.rs) ──
const atToday = (h: number, m: number) => {
    const d = new Date();
    d.setHours(h, m, 0, 0);
    return d.toISOString();
};
const localDayOf = (d: Date) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
const todayKey = () => localDayOf(new Date());
let todayEnabled = TODAY_N !== null;
let todayNoticeAccepted = TODAY_N !== null;
interface MockPlanItem {
    id: string; sync_id: string; day: string; event_key: string; event_id: string | null; title: string;
    start_at: string; end_at: string; meeting_url: string | null; record: boolean; record_on: string; screens: string;
    why: string; user_set: boolean; recording_kind: string | null; notebook: string | null; state: string;
    reason: string | null; meeting_id: string | null; modified_at: string;
}
const planItem = (id: string, title: string, start: [number, number], end: [number, number], extra: Partial<MockPlanItem>): MockPlanItem => ({
    id, sync_id: `sync-${id}`, day: todayKey(), event_key: `x:EXT-${id}@${atToday(...start)}`, event_id: `EV-${id}`, title,
    start_at: atToday(...start), end_at: atToday(...end), meeting_url: null, record: true, record_on: "mac", screens: "none",
    why: "none", user_set: false, recording_kind: "meeting", notebook: null, state: "planned", reason: null, meeting_id: null,
    modified_at: new Date().toISOString(), ...extra,
});
const TODAY_ALL: MockPlanItem[] = [
    planItem("t-standup", "Acme standup", [8, 30], [9, 30], { state: "recorded", why: "recorded_before", notebook: "Acme project", meeting_id: "m-acme-sync" }),
    planItem("t-dana", "1:1 with Dana", [9, 15], [9, 45], { state: "missed", reason: "overlap", why: "picked", user_set: true }),
    planItem("t-sync", "Northwind weekly sync", [10, 0], [10, 45], { state: "recording", why: "call_link", meeting_url: "https://zoom.us/j/555", screens: "window" }),
    planItem("t-design", "Design review: onboarding", [13, 0], [13, 30], { why: "call_link", meeting_url: "https://meet.google.com/abc-defg-hij", screens: "window", notebook: "Acme project" }),
    planItem("t-focus", "Focus time", [15, 0], [17, 0], { record: false, why: "none" }),
    planItem("t-dentist", "Dentist", [17, 30], [18, 0], { record: false, why: "declined", recording_kind: "personal" }),
];
const todayItems: MockPlanItem[] = TODAY_ALL.slice(0, Math.min(TODAY_N ?? 0, TODAY_ALL.length));
const todayRules: any[] = [];
const todayView = () => {
    const want = flags.get("people");
    const n = want === "none" || want === "solo" ? 0 : Math.max(0, Math.min(CAST.length, Number(want ?? 3) || 3));
    const people: Record<string, { email: string; name: string }[]> = {};
    for (const it of todayItems) if (it.meeting_url) people[it.id] = CAST.slice(0, n).map(([name, , email]) => ({ name, email }));
    return {
        day: todayKey(),
        enabled: todayEnabled,
        items: todayEnabled ? todayItems.slice().sort((x, y) => Date.parse(x.start_at) - Date.parse(y.start_at)) : [],
        more: todayEnabled ? Math.max(0, (TODAY_N ?? 0) - TODAY_ALL.length) : 0,
        error: null,
        people,
        // ?paired=1: Today syncs with an iPhone (Record on shows)
        paired: flags.get("paired") === "1",
        // ?nowindow=1: the recording item's Meeting window wasn't found (§11)
        window_not_found: flags.get("nowindow") === "1" ? todayItems.filter((i) => i.state === "recording").map((i) => i.id) : [],
    };
};
// The recorded Today item's recording says it recorded by itself
if (todayItems.some((i) => i.meeting_id === "m-acme-sync")) {
    const m = meetings.find((x) => x.id === "m-acme-sync");
    if (m) m.started_by = "today";
}

/** Always on: on and listening with ?alwayson=1 */
const ao = {
    enabled: ALWAYS_ON,
    notice: ALWAYS_ON,
    state: ALWAYS_ON ? "listening" : "off",
    reason: null as string | null,
    label: null as string | null,
    conversation: null as string | null,
    quiet: "off",
    keep: "forever",
    timer: 0,
    levelTimer: 0,
    line: 0,
};
let recordingNotice = "This meeting is recorded and transcribed with noFriction.";
let loginItem = "not_registered";
const yourDays = new Map<string, any>();

// Three of today's Always on conversations, in the Always on notebook
if (ALWAYS_ON) {
    const convs: [string, number, number, number][] = [
        ["Always on — 7:52 AM", 7, 52, 1260],
        ["Always on — 8:20 AM", 8, 20, 540],
        ["Always on — 9:41 AM", 9, 41, 1980],
    ];
    convs.forEach(([title, h, m, secs], i) => {
        const start = atToday(h, m);
        meetings.push({
            id: `ao-${i + 1}`, title, started_at: start, ended_at: new Date(Date.parse(start) + secs * 1000).toISOString(),
            duration_seconds: secs, calendar_event_id: null, planned_minutes: null, class_name: "Always on", recording_kind: "personal", started_by: "always_on",
        });
    });
}

function aoView() {
    return {
        enabled: ao.enabled, notice_accepted: ao.notice, state: ao.state, reason: ao.reason, label: ao.label,
        conversation: ao.conversation, conversation_started: null, waiting_lines: 0, paused_until: null, quiet_hours: ao.quiet, keep: ao.keep, not_removed: 0,
    };
}
/** Always on's lines: the Personal script, one every few seconds, again and again */
function aoListen() {
    window.clearInterval(ao.timer);
    if (ao.state !== "listening") return;
    const lines = LIVE_SCRIPTS.personal.lines;
    const say = () => {
        if (live && !live.stopped) return; // a recording has the microphone
        const line = lines[ao.line++ % lines.length];
        if (!ao.conversation) {
            ao.conversation = "ao-live";
            if (!meetingById("ao-live")) {
                meetings.unshift({
                    id: "ao-live", title: "Always on — " + new Date().toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit" }),
                    started_at: new Date().toISOString(), ended_at: null, duration_seconds: null, calendar_event_id: null,
                    planned_minutes: null, class_name: "Always on", recording_kind: "personal", started_by: "always_on",
                });
            }
            emitEvent("always_on_changed", null);
        }
        emitEvent("live_transcript", { text: line.text, is_final: true, confidence: 0.93, start: Date.now() / 1000, duration: 2, speaker: line.speaker, utterance_id: `ao-${ao.line}` });
    };
    window.setTimeout(say, 900);
    ao.timer = window.setInterval(say, 3200);
    // The level meter (always_on_level): speech-like level while lines stream
    window.clearInterval(ao.levelTimer);
    ao.levelTimer = window.setInterval(() => {
        if (ao.state !== "listening" || (live && !live.stopped)) return;
        emitEvent("always_on_level", { level: 0.35 + Math.random() * 0.45 });
    }, 120);
}
if (ALWAYS_ON) window.setTimeout(aoListen, 1500);

function yourDayMake(day: string) {
    if (!isPro) throw "PRO_REQUIRED: AI notes, summaries, chat and briefings are part of noFriction Pro.";
    const ofDay = meetings.filter((m) => localDayOf(new Date(m.started_at)) === day && m.ended_at);
    if (ofDay.length === 0) throw "NO_RECORDINGS: No recordings this day";
    const lines = ofDay.slice(0, 6).map((m, i) => `- ${m.title}: ${m.started_by === "always_on" ? "a conversation" : "the meeting"} [${i + 1}](recording:${m.id})`);
    const note = {
        day,
        markdown: [
            "## Decided",
            "- Ship the onboarding changes on Thursday [1](recording:" + ofDay[0].id + ")",
            "## To do",
            "- Send Dana the launch checklist",
            "- Book the follow-up visit",
            "## Conversations and meetings",
            ...lines,
        ].join("\n"),
        created_at: new Date().toISOString(),
        removed: false,
        sources: ofDay.slice(0, 40).map((m) => ({ meeting_id: m.id, title: m.title, started_at: m.started_at, duration_seconds: m.duration_seconds ?? 0, started_by: m.started_by ?? null })),
    };
    yourDays.set(day, note);
    return new Promise((r) => setTimeout(() => { emitEvent("your_day_changed", { day }); r(note); }, 1200));
}

// ── Up next (src-tauri/src/up_next.rs) ──────────────────────────────────

let upNextDismissed = false;
function upNext() {
    if (upNextDismissed || (live && !live.stopped)) return null;
    switch (UP_NEXT) {
        case "routine":
            return { source: "routine", key: "routine:bio 101", title: "BIO 101", detail: "You usually record this on Thursdays around 10:15 AM", notebook: "BIO 101", recording_kind: "class", duration: "60" };
        case "calendar":
            return { source: "calendar", key: "calendar:evt-1:0", title: "Acme project sync", detail: "On your calendar, starts in 4 min", notebook: "Acme project", recording_kind: "meeting", duration: "none" };
        case "call":
            return { source: "call", key: "call:zoom", title: "this call", detail: "Zoom is using the microphone", notebook: null, recording_kind: "meeting", duration: "none" };
        default:
            return null;
    }
}

function linksFor(id: string) {
    const row = meetingById(id);
    const links = (demoById.get(id)?.links ?? []).map((l, i) => {
        const u = new URL(l.url);
        const key = `${u.host}${u.pathname}`.replace(/\/$/, "");
        const first = l.first ? ms(l.first) : null;
        return {
            key,
            url: l.url,
            host: u.host.replace(/^www\./, ""),
            path: u.pathname === "/" ? "" : u.pathname,
            title: l.title ?? null,
            note: l.note ?? null,
            sources: l.sources,
            said_count: l.said ?? 0,
            screen_count: l.screen ?? 0,
            first_ms: first,
            first_at: first !== null && row ? new Date(Date.parse(row.started_at) + first).toISOString() : null,
            first_source: l.firstSource ?? null,
            reference_id: l.sources.includes("added") ? `ref-${id}-${i}` : null,
            created_at: row?.ended_at ?? null,
        };
    });
    return { meeting_id: id, started_at: row?.started_at ?? new Date().toISOString(), links, hidden: [] };
}

function studyFor(id: string) {
    const row = meetingById(id);
    const demo = demoById.get(id);
    const materials: Record<string, unknown> = {};
    for (const [kind, data] of Object.entries(demo?.study ?? {})) {
        materials[kind] = { kind, data, created_at: row?.ended_at ?? new Date().toISOString(), stale: false };
    }
    return {
        meeting_id: id,
        title: row?.title ?? "",
        recording_kind: row?.recording_kind ?? "meeting",
        started_at: row?.started_at ?? new Date().toISOString(),
        duration_ms: (row?.duration_seconds ?? 0) * 1000,
        has_transcript: (demo?.lines?.length ?? 0) > 0,
        materials,
        markers: markers.filter((m) => m.meeting_id === id),
    };
}

const never = () => new Promise(() => {});

/** Fictional people for a recording's calendar event (?people=N). */
const CAST: [string, string, string][] = [
    ["Maya Chen", "Acme", "maya.chen@acme.example"],
    ["Jordan Lee", "Acme", "jordan.lee@acme.example"],
    ["Dana Okafor", "Northwind", "dana@northwind.example"],
    ["Priya Nair", "Northwind", "priya.nair@northwind.example"],
    ["Marcus Bell", "Acme", "marcus.bell@acme.example"],
    ["Sofia Alvarez", "Globex", "sofia@globex.example"],
    ["Tom Becker", "Globex", "tom.becker@globex.example"],
    ["Aiko Tanaka", "Northwind", "aiko@northwind.example"],
    ["Leo Martin", "Acme", "leo.martin@acme.example"],
    ["Nina Petrova", "Globex", "nina.petrova@globex.example"],
];

function meetingPeople(meetingId: string) {
    const want = flags.get("people");
    if (FIRST_RUN || want === "none") return { details: null, people: [] };
    const m = meetingById(meetingId);
    const count = want === "solo" ? 0 : Math.max(0, Math.min(CAST.length, Number(want ?? 3) || 3));
    const start = m ? new Date(m.started_at) : new Date();
    const person = (i: number, name: string, company: string, email: string, self = false) => ({
        id: `p${i}`,
        email,
        name,
        company,
        company_domain: email.split("@")[1],
        linkedin_url: i === 1 ? "https://www.linkedin.com/in/example" : null,
        notes: null,
        is_self: self,
        role: i === 1 ? "organizer" : null,
        meeting_count: 3,
        last_met: null,
    });
    return {
        details: {
            meeting_id: meetingId,
            calendar_event_id: `ev-${meetingId}`,
            event_title: m?.title ?? "Acme project sync",
            scheduled_start: start.toISOString(),
            scheduled_end: new Date(start.getTime() + 50 * 60_000).toISOString(),
            location: "Zoom",
            meeting_url: "https://example.com/join",
            notes: "Agenda: launch checklist, billing load test, onboarding numbers.",
            calendar_name: "Work",
            organizer_email: CAST[0][2],
        },
        people: [person(0, "You", "Acme", "you@acme.example", true), ...CAST.slice(0, count).map(([n, c, e], i) => person(i + 1, n, c, e))],
    };
}

function handle(cmd: string, args: Args): unknown {
    const a = args ?? {};
    switch (cmd) {
        // Event bus
        case "plugin:event|listen": {
            const set = listeners.get(a.event) ?? new Set<number>();
            set.add(a.handler);
            listeners.set(a.event, set);
            return a.handler;
        }
        case "plugin:event|unlisten":
            listeners.get(a.event)?.delete(a.eventId);
            return null;
        case "plugin:event|emit":
        case "plugin:event|emit_to":
            emitEvent(a.event, a.payload);
            return null;

        // Startup, build, AI, subscription
        case "check_init_status":
            return "Ready";
        case "debug_log":
            return null;
        case "get_build_capabilities":
            return CAPABILITIES;
        case "store_entitlement":
        case "store_restore":
            return entitlement();
        case "store_products":
            return { products: PRODUCTS };
        case "store_purchase":
            isPro = true;
            emitEvent("subscription-changed", entitlement());
            return { status: "purchased", entitlement: entitlement() };
        case "store_manage_subscriptions":
            return null;
        case "ai_status":
            if (AI_OPENAI) {
                return {
                    text: { provider: "custom", name: "ChatGPT (OpenAI)", model: "gpt-6-luna", local: false, consent: openaiConsent, state: openaiConsent ? "ready" : "consent_required" },
                    vision: null,
                    text_ready: openaiConsent,
                    vision_ready: false,
                    what_leaves: "Transcripts and titles go to api.openai.com when you use an AI feature.",
                };
            }
            return AI_NONE ? { text: null, vision: null, text_ready: false, vision_ready: false, what_leaves: "Nothing leaves this Mac." } : AI_STATUS;
        case "ai_grant_consent":
            openaiConsent = true;
            return null;
        case "ai_list_providers":
            if (AI_OPENAI) {
                return AI_PROVIDERS.map((p) =>
                    p.id === "custom"
                        ? { ...p, name: "ChatGPT (OpenAI)", preset: "openai", base_url: "https://api.openai.com/v1", configured: true, last4: "a1b2", consent: openaiConsent, needs_consent: !openaiConsent, model: "gpt-6-luna", active_text: true }
                        : { ...p, active_text: false },
                );
            }
            return AI_NONE ? AI_PROVIDERS.map((p) => ({ ...p, active_text: false })) : AI_PROVIDERS;
        case "ai_list_presets":
            return AI_PRESETS;
        case "ai_test":
            return { ok: true, class: "connected", message: "Connected. The endpoint answered." };
        // Connecting in one step (src-tauri/src/ai/connect.rs)
        case "ai_connect":
            return { ok: true, class: "connected", message: "Connected.", needs_consent: false, name: AI_PRESETS.find((p) => p.base_url === a.baseUrl)?.name ?? "Custom (OpenAI-compatible)", model: a.model };
        case "ai_sign_in":
            return new Promise((r) => setTimeout(() => r({ ok: true, class: "connected", message: "Connected.", needs_consent: false, name: "OpenRouter (every model)", model: "anthropic/claude-sonnet-5.5" }), 1500));
        case "ai_sign_in_cancel":
            return null;
        case "ai_find_local":
            return [{ name: "Ollama", base_url: "http://127.0.0.1:11434/v1", models: ["llama3.2:3b", "qwen3:8b"] }];
        case "plugin:app|version":
            return CAPABILITIES.version;
        case "get_vault_status":
            return { configured: false, path: null, valid: false, topicCount: 0, totalFiles: 0 };
        case "get_setting":
            return settingsStore.get(a.key) ?? null;
        // Export to Obsidian is Pro (entitlement::require_pro_feature)
        case "set_vault_path":
        case "export_meeting_to_vault":
            if (!isPro) throw "PRO_REQUIRED:obsidian: Export to Obsidian is part of noFriction Pro.";
            return null;
        case "set_setting":
            if (a.key === "obsidian_auto_export" && a.value === "true" && !isPro) {
                throw "PRO_REQUIRED:obsidian: Export to Obsidian is part of noFriction Pro.";
            }
            settingsStore.set(a.key, a.value);
            return null;

        // The notebook page
        case "get_notebook_overview":
            return notebookOverview(a.notebook);
        case "get_notebook_review":
            return notebookReview(a.notebook);
        case "get_recording_items":
            return (notesOf(a.meetingId)?.action_items ?? []).map((x) => ({
                key: itemKey(x.task),
                task: x.task,
                done: doneItems.has(`${a.meetingId}:${itemKey(x.task)}`),
            }));
        case "set_notebook_item_done":
            if (a.done) doneItems.add(`${a.meetingId}:${a.key}`);
            else doneItems.delete(`${a.meetingId}:${a.key}`);
            return null;

        // Up next
        case "get_up_next":
            return upNext();
        case "dismiss_up_next":
            upNextDismissed = true;
            emitEvent("up_next", null);
            return null;
        // Today (commands/today.rs)
        case "today_get":
        case "today_refresh":
            return todayView();
        case "today_set_item": {
            const it = todayItems.find((i) => i.id === a.id);
            if (!it) throw "NOT_FOUND: that meeting isn't on today's list";
            const p = a.patch ?? {};
            if (it.state !== "planned" && (p.record !== undefined || p.screens !== undefined)) throw "ALREADY_STARTED: that meeting already started";
            if (p.record !== undefined) {
                it.record = !!p.record;
                if (it.record) it.why = "picked";
            }
            if (p.screens) it.screens = p.screens;
            if (p.record_on) {
                if (p.record_on !== "mac" && flags.get("paired") !== "1") throw "INVALID: record_on";
                it.record_on = p.record_on;
            }
            if (p.kind) it.recording_kind = p.kind;
            if (p.notebook !== undefined) it.notebook = p.notebook || null;
            it.user_set = true;
            emitEvent("today_changed", null);
            return { ...it };
        }
        case "today_set_enabled":
            if (a.enabled && !a.noticeAccepted && !todayNoticeAccepted) throw "NOTICE_REQUIRED: the notice must be accepted first";
            if (a.enabled && a.noticeAccepted) todayNoticeAccepted = true;
            todayEnabled = !!a.enabled;
            if (todayEnabled && todayItems.length === 0 && TODAY_N === null) todayItems.push(...TODAY_ALL.slice(2, 5));
            emitEvent("today_changed", null);
            return todayView();
        case "today_rules_list":
            return todayRules.slice();
        case "today_rule_add": {
            const r = a.rule ?? {};
            const label = r.kind === "call_link" ? "Meetings with a call link" : r.kind === "person" ? r.label ?? r.value : todayItems.find((i) => i.event_key.includes(`EXT-${String(r.value).replace(/^EXT-/, "")}`))?.title ?? "This series";
            const existing = todayRules.findIndex((x) => x.kind === r.kind && x.value === (r.value ?? ""));
            const rule = { id: `rule-${todayRules.length + 1}`, sync_id: `rs-${todayRules.length + 1}`, kind: r.kind, value: r.value ?? "", label, action: r.action, record_on: "mac", screens: "none", created_at: new Date().toISOString(), modified_at: new Date().toISOString() };
            if (existing >= 0) todayRules[existing] = rule;
            else todayRules.push(rule);
            emitEvent("today_changed", null);
            return rule;
        }
        case "today_rule_delete": {
            const i = todayRules.findIndex((x) => x.id === a.id);
            if (i < 0) throw "NOT_FOUND: that rule doesn't exist";
            todayRules.splice(i, 1);
            return null;
        }
        case "meeting_apps_installed":
            return [
                { name: "Zoom", for_meet: false },
                { name: "Microsoft Teams", for_meet: false },
                { name: "Safari", for_meet: true },
            ];
        // Always on (commands/always_on.rs)
        case "always_on_status":
            return aoView();
        case "always_on_set":
            if (a.enabled) {
                if (!a.noticeAccepted && !ao.notice) throw "NOTICE_REQUIRED: the notice must be accepted first";
                if (FIRST_RUN) throw "MODEL_MISSING: Always on needs the speech model";
                ao.notice = true;
                ao.enabled = true;
                ao.state = "listening";
                ao.reason = ao.label = null;
                aoListen();
            } else {
                ao.enabled = false;
                ao.state = "off";
                ao.conversation = null;
                aoListen();
            }
            emitEvent("always_on_changed", null);
            return aoView();
        case "always_on_pause":
            if (!ao.enabled) throw "OFF: Always on is off";
            ao.state = "paused";
            ao.reason = "owner";
            ao.label = "Paused";
            ao.conversation = null;
            aoListen();
            emitEvent("always_on_changed", null);
            return aoView();
        case "always_on_resume":
            if (!ao.enabled) throw "OFF: Always on is off";
            ao.state = "listening";
            ao.reason = ao.label = null;
            aoListen();
            emitEvent("always_on_changed", null);
            return aoView();
        case "quiet_hours_set": {
            const v = String(a.value ?? "").trim();
            if (v !== "off" && !/^\d\d:\d\d-\d\d:\d\d$/.test(v)) throw "INVALID: quiet_hours";
            ao.quiet = v;
            return v;
        }
        case "always_on_keep_preview":
            return a.value === "forever" ? 0 : a.value === "7" ? 2 : 0;
        case "always_on_keep_set":
            ao.keep = a.value;
            return { keep: a.value, removed: 0, failed: 0, waiting: false };
        // The recording notice, Open at login
        case "recording_notice_get":
            return recordingNotice;
        case "recording_notice_set": {
            const t = String(a.text ?? "").trim();
            if (!t || [...t].length > 280) throw "INVALID: notice";
            recordingNotice = t;
            return t;
        }
        case "recording_notice_copy":
            return null;
        case "recording_opened":
            return null;
        case "login_item_status":
            return loginItem;
        case "login_item_set":
            loginItem = a.enabled ? "enabled" : "not_registered";
            return loginItem;
        // Your day (commands/always_on.rs)
        case "your_day_get":
            return yourDays.get(a.day) ?? null;
        case "your_day_make":
            return yourDayMake(a.day);
        case "request_calendar_access":
            return true;
        case "open_system_settings":
            return null;

        // Notes being made
        case "get_notes_status":
            return notesRuns.get(a.meetingId) ?? null;
        case "get_ai_automation":
            return { autoReport: true };
        case "set_ai_automation":
            return { autoReport: !!a.autoReport };
        case "get_local_stt_status":
            return {
                ready: !FIRST_RUN,
                resolved_model: "large-v3-turbo-q5_0",
                preferred_model: "large-v3-turbo-q5_0",
                models: [
                    { name: "large-v3-turbo-q5_0", size_mb: 547, description: "Recommended", installed: !FIRST_RUN, active: !FIRST_RUN },
                    { name: "base.en", size_mb: 142, description: "Smaller", installed: false, active: false },
                ],
            };
        case "get_settings":
            return { deepgram_api_key: null, secret_status: {}, selected_microphone: null, selected_monitor: null, auto_start_recording: false, show_notifications: true };
        case "get_feature_flags":
            return {};
        case "get_meeting_end_status":
            return { monitoring: false, pending: null };
        case "get_auto_stop_settings":
            return { enabled: true, silenceMinutes: 10 };
        case "check_permissions":
            return FIRST_RUN
                ? { microphone: false, screen_recording: false, accessibility: false, calendar: false }
                : { microphone: true, screen_recording: true, accessibility: false, calendar: true };
        case "get_microphone_auth_status":
            return FIRST_RUN ? "not_determined" : "authorized";
        case "download_whisper_model":
            // First run: the recommended model is part-way down (a progress line)
            emitEvent("whisper_download_progress", { model: a.model, downloaded_bytes: 212 * 1_048_576, total_bytes: 547 * 1_048_576, done: false, error: null });
            return never();
        case "set_active_provider":
        case "set_local_whisper_model":
            return null;

        // Recordings
        case "get_meetings": {
            const nb = typeof a.notebook === "string" ? a.notebook.toLowerCase() : null;
            const list = meetings
                .filter((m) => !nb || (m.class_name ?? "").toLowerCase() === nb)
                .slice()
                .sort((x, y) => Date.parse(y.started_at) - Date.parse(x.started_at));
            return list.slice(0, a.limit ?? 50);
        }
        case "get_meeting":
            return meetingById(a.meetingId);
        case "list_recent_notebooks":
            return RECENT_NOTEBOOKS;
        case "get_record_prefs":
            return { defaultKind: "meeting", defaultDuration: "none", recentNotebooks: RECENT_NOTEBOOKS };
        case "set_meeting_notebook": {
            const m = meetingById(a.meetingId);
            if (m) m.class_name = a.notebook ?? null;
            return a.notebook ?? null;
        }
        case "set_meeting_recording_kind": {
            const m = meetingById(a.meetingId);
            if (m) m.recording_kind = a.kind;
            return a.kind;
        }
        case "update_meeting_title": {
            const m = meetingById(a.meetingId);
            if (m) m.title = a.title;
            return null;
        }
        case "delete_meeting":
            return null;
        // ?match=1: the newest recording overlaps a calendar event, so its
        // row carries "Name it after the event?" with Rename (a control
        // inside the row: the row's own button must never include it)
        case "match_recording_to_calendar":
            if (flags.get("match") !== "1" || a.meetingId !== meetings[0]?.id) return null;
            return {
                meeting_id: a.meetingId,
                event_id: "ev-overlap",
                event_title: "Northwind quarterly review",
                attendee_count: 4,
                attendee_names: ["Dana Okafor", "Priya Nair", "Aiko Tanaka"],
                attendee_emails: [],
                start_time: new Date().toISOString(),
                end_time: new Date().toISOString(),
            };

        case "get_transcripts": {
            const tl = timelineFor(a.meetingId);
            const start = Date.parse(tl.started_at ?? new Date().toISOString());
            return tl.transcripts.map((t) => ({
                id: Number(t.id),
                meeting_id: a.meetingId,
                text: t.text,
                speaker: t.speaker,
                timestamp: new Date(start + t.timestamp_ms).toISOString(),
                is_final: true,
                confidence: 0.95,
            }));
        }
        case "get_synced_timeline":
            return timelineFor(a.meetingId);
        case "get_frame_thumbnail": {
            const image = imageOfFrame(String(a.frameId));
            if (!image) return null;
            return imageBase64(`/frames/${image}${a.thumbnail ? "-thumb" : ""}.jpg`);
        }
        case "get_frame_count":
            return timelineFor(a.meetingId).frames.length;
        case "get_frames":
            return [];
        case "get_meeting_ai_status":
            return { has_notes: !!demoById.get(a.meetingId)?.notes, notes_stale: false, has_study: !!demoById.get(a.meetingId)?.study, study_stale: false };
        case "list_redactions":
        case "list_failed_redactions":
        case "list_video_blank_jobs":
            return [];

        // People / calendar. The recording's event is always there (it used
        // to be left out, and a ten-person invite filled the page unseen)
        case "get_meeting_people":
            return meetingPeople(a.meetingId);
        case "get_calendar_access_status":
            return FIRST_RUN ? "not_determined" : "authorized";
        case "list_people":
            return [];
        case "get_meeting_attendees":
            return [];

        // Notes, study, links
        case "get_meeting_notes":
            return notesFor(a.meetingId);
        case "get_study_guide":
            return studyFor(a.meetingId);
        case "list_meeting_links":
            return linksFor(a.meetingId);
        case "get_browser_url_capture":
            return false;
        case "open_meeting_link":
            return null;

        // Markers
        case "list_markers":
            return markers.filter((m) => m.meeting_id === a.meetingId).sort((x, y) => x.offset_ms - y.offset_ms);
        case "mark_moment": {
            if (!live || live.stopped) throw "Not recording";
            const off = Date.now() - live.startedAt;
            const m: Marker = {
                id: `${live.id}-mk${markers.length + 1}`,
                meeting_id: live.id,
                ts: new Date().toISOString(),
                kind: a.kind ?? "important",
                note: a.note ?? null,
                created_at: new Date().toISOString(),
                offset_ms: off,
            };
            markers.push(m);
            return m;
        }
        case "add_note": {
            // Always on: into the current conversation, starting one if none is open
            if ((!live || live.stopped) && ao.state === "listening") {
                if (!ao.conversation) {
                    ao.conversation = "ao-live";
                    if (!meetingById("ao-live")) {
                        meetings.unshift({ id: "ao-live", title: "Always on — now", started_at: new Date().toISOString(), ended_at: null, duration_seconds: null, calendar_event_id: null, planned_minutes: null, class_name: "Always on", recording_kind: "personal", started_by: "always_on" });
                    }
                }
                const row = meetingById(ao.conversation)!;
                const m: Marker = { id: `${row.id}-mk${markers.length + 1}`, meeting_id: row.id, ts: new Date().toISOString(), kind: "note", note: String(a.text ?? "").trim(), created_at: new Date().toISOString(), offset_ms: Date.now() - Date.parse(row.started_at) };
                markers.push(m);
                emitEvent("note_added", m);
                return m;
            }
            if (!live || live.stopped) throw "Start a recording to type a note.";
            const m: Marker = {
                id: `${live.id}-mk${markers.length + 1}`,
                meeting_id: live.id,
                ts: new Date().toISOString(),
                kind: "note",
                note: String(a.text ?? "").trim(),
                created_at: new Date().toISOString(),
                offset_ms: Date.now() - live.startedAt,
            };
            markers.push(m);
            emitEvent("note_added", m);
            return m;
        }
        case "add_marker": {
            const row = meetingById(a.meetingId);
            const start = row ? Date.parse(row.started_at) : Date.now();
            const m: Marker = {
                id: `${a.meetingId}-mk${markers.length + 1}`,
                meeting_id: a.meetingId,
                ts: new Date(start + a.offsetMs).toISOString(),
                kind: a.kind ?? "important",
                note: a.note ?? null,
                created_at: new Date().toISOString(),
                offset_ms: a.offsetMs,
            };
            markers.push(m);
            return m;
        }
        case "update_marker": {
            const m = markers.find((x) => x.id === a.id);
            if (!m) throw "Marker not found";
            if (a.kind) m.kind = a.kind;
            if (a.clearNote) m.note = null;
            else if (typeof a.note === "string") m.note = a.note;
            return { ...m };
        }
        case "delete_marker": {
            const i = markers.findIndex((x) => x.id === a.id);
            if (i >= 0) markers.splice(i, 1);
            return null;
        }

        // Recording
        case "start_recording": {
            const id = startFromPlan(a.plan ?? null);
            // As start_recording_core does, for every start (docs/AUTO_RECORDING.md §6.5)
            emitEvent("recording-started", { meetingId: id, startedBy: null, planItemId: null });
            return id;
        }
        case "stop_recording": {
            const stopped = live && !live.stopped ? live.id : null;
            stopLive();
            // Automatic notes (meeting_notes::run::after_stop), when AI is set up
            if (stopped && isPro && !AI_NONE) void runNotes(stopped);
            emitEvent("up_next", upNext());
            return null;
        }
        case "pause_recording":
        case "resume_recording":
        case "set_accessibility_meeting_id":
        case "set_genie_mode":
            return null;
        case "get_recording_status":
            return {
                is_recording: !!live && !live.stopped,
                duration_seconds: live ? Math.round((Date.now() - live.startedAt) / 1000) : 0,
                video_frames: live?.frames.length ?? 0,
                audio_samples: live ? Math.round((Date.now() - live.startedAt) * 16) : 0,
                audio_warning: null,
            };
        case "get_timed_recording_status":
            return timedStatus();
        case "extend_timed_recording":
            if (live?.deadline) live.deadline += 15 * 60_000;
            return timedStatus();
        case "remove_timed_recording_limit":
            if (live) live.deadline = null;
            return timedStatus();
        case "get_live_insights": {
            if (!live || live.id !== a.meetingId) return [];
            const L = live;
            const elapsed = (Date.now() - L.realStart) / 1000;
            return LIVE_SCRIPTS[L.kind].insights
                .filter((i) => i.at <= elapsed)
                .map((i, n) => ({ type: i.type, id: `${L.id}-ins${n}`, text: i.text, assignee: i.assignee, timestamp_ms: L.realStart + i.at * 1000 }));
        }
        case "get_capture_targets":
            return [];
        case "list_capture_sources":
            return [{ target: { kind: "display", id: 1 }, title: "Main display", app_name: null, width: 3024, height: 1964, is_primary: true, thumbnail: null }];
        case "set_capture_targets":
            return null;
        case "snap_capture_target":
            return { path: "/frames/acme-1-thumb.jpg", label: "Main display" };
        case "get_capture_mode":
            return "Paused";

        // The one search, topics, devices (the Ive pass's Recordings and Settings)
        case "search_recordings":
            return searchRecordings(String(a.query ?? ""));
        case "list_topics":
            return topicIndex();
        case "get_meeting_topics":
            return topicsFor(String(a.meetingId)).map((t, i) => ({
                ...t,
                id: `${a.meetingId}-t${i}`,
                meeting_id: a.meetingId,
                confidence: null,
                source: "ai",
                created_at: new Date().toISOString(),
            }));
        case "get_audio_devices":
            return [{ id: "builtin", name: "MacBook Pro Microphone", is_default: true, is_input: true }];

        // AI (Pro in the Mac App Store build: ai::client::complete → PRO_REQUIRED)
        // Read the screens: looking sends nothing; reading is an AI feature
        case "plan_screen_reading":
            return screenPlan(a.meetingId);
        case "get_screen_readings":
            return screenReadings(a.meetingId);
        case "read_screens":
            if (!isPro) throw "PRO_REQUIRED: noFriction Pro unlocks the AI features.";
            return readScreens(a.meetingId, a.confirmed);
        case "stop_screen_reading":
            return stopScreenReading(a.meetingId);
        case "forget_screen_reading":
            return forgetScreenReading(a.meetingId, a.stateId);
        case "forget_skipped_screen_readings":
            return forgetSkippedScreenReadings(a.meetingId);
        case "generate_meeting_report":
        case "fill_in_notes":
        case "draft_followup_email":
        case "generate_study_guide":
            if (!isPro) throw "PRO_REQUIRED: noFriction Pro unlocks the AI features.";
            if (cmd === "generate_meeting_report") {
                // Notes made again start without what was filled in
                filledNotes.delete(a.meetingId);
                return runNotes(a.meetingId);
            }
            if (cmd === "fill_in_notes") return runFill(a.meetingId);
            if (cmd === "draft_followup_email") {
                return { subject: "Acme sync: decisions and next steps", body: "Hi all,\n\nThanks for today. We locked the plan names and agreed to test onboarding with five beta teams.\n\nPriya", to: ["dana@example.com", "marcus@example.com"] };
            }
            return null;

        // Lessons (src-tauri/src/lessons): one course made with Make lesson
        case "lessons_list_catalog":
            return lessonsMade
                ? [{ id: demoLessonSet.id, title: demoLessonSet.title, subtitle: demoLessonSet.subtitle ?? null, level: demoLessonSet.level ?? null, provenance: "generated", sourceRecordingId: "m-bio-membrane", contentFingerprint: "demo", schemaMajor: 1, importedAt: new Date().toISOString() }]
                : [];
        case "lessons_get_set":
            return demoLessonSet;
        case "lessons_set_dir":
            return "/demo/lessons/gen-bio-101-cell";
        case "lessons_get_lesson":
            return a.lessonId === "l2" ? demoLesson2 : demoLesson1;
        case "lessons_get_progress":
            if (a.lessonId === "l1") return { explainersSeen: ["l1-e1", "l1-e2"], workedExamplesSeen: [], checkpointBestPct: 83, checkpointPassed: true, lastViewedExplainerId: null };
            if (a.lessonId === "l2") return { explainersSeen: ["l2-e1"], workedExamplesSeen: [], checkpointBestPct: 0, checkpointPassed: false, lastViewedExplainerId: "l2-e1" };
            return null;
        case "lessons_export_certificate":
            return null;
        case "lessons_save_progress":
            return null;
        case "lessons_review_due":
            return [];
        case "lessons_dashboard":
            return {
                setId: demoLessonSet.id,
                concepts: (demoLessonSet.concepts as { id: string; name: string }[]).map((c, i) => ({ conceptId: c.id, name: c.name, score: [92, 88, 46, 20][i] ?? 0, mastered: i < 2 })),
                checkpointsPassed: 1,
                totalLessons: (demoLessonSet.lessons as unknown[]).length,
                examUnlocked: false,
                readinessPct: 58,
                readinessLabel: "Getting there",
            };
        case "lessons_make_from_recording": {
            if (!isPro) throw "PRO_REQUIRED: noFriction Pro unlocks the AI features.";
            const steps = ["Naming the concepts", "Planning the lessons", "Writing the explanations", "Writing the checkpoint", "Writing the exam"];
            return new Promise((resolve) => {
                steps.forEach((label, i) => setTimeout(() => emitEvent("lessons_progress", { meeting_id: a.meetingId, done: i, total: steps.length, label }), 300 * i));
                setTimeout(() => {
                    lessonsMade = true;
                    resolve({ setId: demoLessonSet.id, title: demoLessonSet.title, lessons: (demoLessonSet.lessons as unknown[]).length, failed: [] });
                }, 300 * steps.length + 200);
            });
        }

        // Export (src-tauri/src/export_package, docs/EXPORT.md)
        case "get_export_draft": {
            const row = meetingById(a.meetingId);
            const t = timelineFor(a.meetingId);
            const study = studyFor(a.meetingId);
            const start = row ? new Date(row.started_at) : new Date();
            const pad = (n: number) => String(n).padStart(2, "0");
            const mins = Math.round((row?.duration_seconds ?? 0) / 60);
            const notes = notesFor(a.meetingId);
            return {
                meeting_id: a.meetingId,
                title: row?.title ?? "",
                kind: row?.recording_kind ?? "meeting",
                when: start.toLocaleString("en-GB", { weekday: "long", day: "numeric", month: "long", year: "numeric", hour: "2-digit", minute: "2-digit" }),
                duration: mins ? `${mins} min` : null,
                folder: `${start.getFullYear()}-${pad(start.getMonth() + 1)}-${pad(start.getDate())} ${(row?.title ?? "Recording").replace(/[^\p{L}\p{N} _-]+/gu, " ").replace(/\s+/g, " ").trim()}`,
                notes: notes ? { generated_at: notes.generated_at, stale: false, summary: notes.summary } : null,
                guide_parts: Object.keys(study.materials),
                marks: study.markers.length,
                links: linksFor(a.meetingId).links.length,
                transcript_lines: t.transcripts.length,
                fingerprint: `fp-${t.transcripts.length}`,
                items: t.frames.map((f: { id: string; timestamp_ms: number }, i: number) => ({
                    id: f.id,
                    ms: f.timestamp_ms,
                    source: i === 1 ? "photo" : "screen",
                    label: i === 1 ? null : "Keynote — " + (row?.title ?? ""),
                })),
            };
        }
        case "get_export_image": {
            const image = imageOfFrame(String(a.itemId));
            if (!image) throw "That picture is gone.";
            return imageBase64(`/frames/${image}${a.small ? "-thumb" : ""}.jpg`);
        }
        case "export_highlights": {
            if (!isPro) throw "PRO_REQUIRED: noFriction Pro unlocks the AI features.";
            const lines = timelineFor(a.meetingId).transcripts;
            const pick = [0, Math.floor(lines.length / 2), lines.length - 1].filter((v, i, arr) => v >= 0 && arr.indexOf(v) === i);
            return pick.map((i) => ({ ms: lines[i].timestamp_ms, label: ["How it started", "The key decision", "Next steps agreed"][pick.indexOf(i)], quote: lines[i].text.split(" ").slice(0, 12).join(" ") }));
        }
        case "export_captions": {
            if (!isPro) throw "PRO_REQUIRED: noFriction Pro unlocks the AI features.";
            const frames = timelineFor(a.meetingId).frames as { id: string }[];
            const ids: string[] = a.itemIds?.length ? a.itemIds : frames.map((f) => f.id);
            const chosen = a.pick ? ids.filter((_, i) => i % 2 === 0).slice(0, a.pick) : ids;
            // One caption per slide of the demo deck, as the AI would write them from what was said
            const CAPTIONS = [
                "Today's agenda: roadmap, beta feedback and onboarding",
                "The Q4 roadmap: the private beta wraps up on the 24th",
                "Plan names are locked; billing moves to the week after",
                "Sign-ups are up 24% week over week since the waitlist opened",
                "What the beta teams said: setup still takes too long",
                "The new onboarding: workspace, first project, invite your team",
                "Launch checklist: three of eight items done",
                "Open risks: billing load, help center content and plan names",
            ];
            return chosen.map((id) => ({ id, caption: CAPTIONS[frames.findIndex((f) => f.id === id) % CAPTIONS.length] }));
        }
        case "save_export_package":
            return `/Users/demo/Desktop/${a.destination === "zip" ? "export.zip" : "export"}`;
        case "reveal_export":
            return null;

        // Chat (chat.rs)
        case "list_chat_threads":
            return chatThreads;
        case "get_chat_thread": {
            const t = chatThreads.find((x) => x.id === a.threadId);
            return { thread: t, messages: chatMessages.filter((m) => m.thread_id === a.threadId) };
        }
        case "delete_chat_thread":
            return null;
        case "chat_scope_summary":
            return scopeSummary(a.scope);
        // Storage (space.rs). ?space=small: little to do; default: a library
        // with full-size screens and old screen video, as on the owner's Mac
        case "take_app_link":
            return null;
        case "space_overview":
            return spaceOverview();
        case "space_sizes":
            return spaceOverview().recordings.map((r: any) => [r.meeting_id, r.total_bytes]);
        case "space_make_smaller":
            return spaceRun(a.meetingId ?? null, "smaller");
        case "space_remove_video":
            return spaceRun(a.meetingId ?? null, "video");
        case "space_remove_screens":
            return spaceRun(a.meetingId, "screens");
        case "space_clear_leftovers":
            return spaceRun(null, "leftover");
        case "space_set_screen_size":
            spaceState.screen_size = a.size === "full" ? "full" : "smaller";
            return null;
        case "space_set_keep_screens":
            spaceState.keep = Number(a.days) || 0;
            return spaceRun(null, "keep");
        case "chat_ask":
            if (!isPro) throw "PRO_REQUIRED: noFriction Pro unlocks the AI features.";
            if (AI_OPENAI && !openaiConsent) throw "CONSENT_REQUIRED:custom";
            return streamedAnswer(a.requestId, chatAnswer(a.threadId ?? null, a.scope, String(a.message ?? "")));
        // Ask: a question about the recording you are in (chat/live.rs)
        case "chat_ask_recording":
            if (!isPro) throw "PRO_REQUIRED: noFriction Pro unlocks the AI features.";
            if (AI_OPENAI && !openaiConsent) throw "CONSENT_REQUIRED:custom";
            return streamedAnswer(a.requestId, chatAnswer(a.threadId ?? null, { kind: "meeting", value: a.meetingId }, String(a.message ?? "")));
        case "chat_recording_knows": {
            const running = live && live.id === a.meetingId;
            return {
                meeting_id: a.meetingId,
                title: meetingById(a.meetingId)?.title ?? "Acme project sync",
                kind: "meeting",
                notebook: "Acme project",
                recording: !!running,
                lines: 42,
                tagged: 30,
                people: [
                    { name: "You", company: null, role: null, you: true },
                    { name: "Maya Chen", company: "Acme", role: "organizer", you: false },
                    { name: "Jordan Lee", company: "Acme", role: null, you: false },
                ],
                event: "Acme project sync",
                event_details: true,
                saved_notes: false,
                notes: 2,
                related: 2,
            };
        }
        case "chat_thread_for_recording": {
            const t = chatThreads.find((x) => x.scope?.kind === "meeting" && x.scope?.value === a.meetingId);
            return t ? { thread: t, messages: chatMessages.filter((m) => m.thread_id === t.id) } : null;
        }

        // Sync (Settings → Sync, sync/commands.rs): Pro only, one paired
        // iPhone, and a fictional pairing code (mock/pairing-qr.svg)
        case "sync_status":
            return syncStatus();
        case "sync_set_enabled":
            if (!isPro) throw "PRO_REQUIRED:sync: Sync is part of noFriction Pro.";
            syncEnabled = !!a.enabled;
            return syncStatus();
        case "sync_pair_start":
            if (!isPro) throw "PRO_REQUIRED:sync: Sync is part of noFriction Pro.";
            return { link: PAIRING_LINK, qr_svg: pairingQrSvg, expires_in_secs: 300 };
        case "sync_pair_cancel":
            return null;
        case "sync_forget":
            syncDevices = syncDevices.filter((d) => d.id !== a.deviceId);
            return syncStatus();

        // Plugins (dialogs, opener)
        case "plugin:dialog|ask":
        case "plugin:dialog|confirm":
            return false;
        case "plugin:dialog|message":
        case "plugin:opener|open_url":
            return null;
        case "plugin:dialog|open":
            // A fictional folder (Settings → Export to Obsidian → Choose folder)
            return "/Users/demo/Documents/Vault";
    }
    console.warn("[mock] unhandled", cmd, args);
    return null;
}

// ── Sync (fictional: a demo iPhone, a pairing link to a private address) ──

// The link has the real format (docs/SYNC.md: nfsync:1?id&n&fp&h&p&c) with
// made-up values; the QR in pairing-qr.svg encodes exactly this string.
const PAIRING_LINK =
    "nfsync:1?id=demo-mac-7f3a&n=Demo%20MacBook%20Pro&fp=1458145e68f2ad1db7c946e7b31eb088b42923ec3bdcf596dd2d36170a6bc631&h=192.168.1.24&p=52817&c=K7M2QX9D4T";
let syncEnabled = true;
let syncDevices = [
    {
        id: "demo-iphone",
        name: "Demo iPhone",
        paired_at: new Date(Date.now() - 6 * 86_400_000).toISOString(),
        last_sync_at: new Date(Date.now() - 4 * 60_000).toISOString(),
        last_error: null as string | null,
    },
];
const syncStatus = () => ({
    enabled: syncEnabled,
    running: syncEnabled && isPro,
    pro: isPro,
    devices: isPro ? syncDevices : [],
    last_synced_at: isPro ? (syncDevices[0]?.last_sync_at ?? null) : null,
});

// ── Chat from the demo data ──────────────────────────────────────────

const chatThreads: any[] = [];
const chatMessages: any[] = [];

function scopeMeetings(scope: any) {
    if (!scope || scope.kind === "all") return meetings;
    if (scope.kind === "notebook") return meetings.filter((m) => (m.class_name ?? "").toLowerCase() === String(scope.value ?? "").toLowerCase());
    if (scope.kind === "meeting") return meetings.filter((m) => m.id === scope.value);
    if (scope.kind === "topic") return meetings.filter((m) => topicsFor(m.id).some((t) => t.key === scope.value));
    return meetings;
}

function scopeLabel(scope: any) {
    if (!scope || scope.kind === "all") return "All recordings";
    if (scope.kind === "notebook") return String(scope.value);
    if (scope.kind === "meeting") return meetingById(scope.value)?.title ?? "This recording";
    return topicIndex().topics.find((t) => t.key === scope.value)?.label ?? "This topic";
}

function scopeSummary(scope: any) {
    const ms_ = scopeMeetings(scope);
    return {
        label: scopeLabel(scope),
        count: ms_.length,
        recent_titles: ms_.slice(0, 3).map((m) => m.title),
        topics: [...new Set(ms_.flatMap((m) => topicsFor(m.id).map((t) => t.label)))].slice(0, 4),
        notebooks: [...new Set(ms_.map((m) => m.class_name).filter(Boolean))],
        kinds: [...new Set(ms_.map((m) => m.recording_kind))],
    };
}

// ── Storage (space.rs) ───────────────────────────────────────────────

const SPACE_SMALL = new URLSearchParams(window.location.search).get("space") === "small";
const spaceState = {
    screen_size: "smaller",
    keep: 0,
    /** Per recording: [screens bytes, pictures, video bytes, what smaller saves] */
    recs: new Map<string, [number, number, number, number]>(),
    leftover: SPACE_SMALL ? 0 : 3_400_000,
};

function spaceOverview(): any {
    const all: any[] = meetings;
    if (spaceState.recs.size === 0) {
        all.forEach((m: any, i: number) => {
            const mins = Math.max(5, Math.round((m.duration_seconds ?? 1800) / 60));
            const pictures = Math.round(mins * 1.7);
            const screens = pictures * (SPACE_SMALL ? 150_000 : 430_000);
            spaceState.recs.set(m.id, [screens, pictures, SPACE_SMALL || i % 4 === 3 ? 0 : 110_000_000, SPACE_SMALL ? 0 : Math.round(screens * 0.58)]);
        });
    }
    const recordings = all
        .map((m: any) => {
            const [screens, pictures, video, saves] = spaceState.recs.get(m.id) ?? [0, 0, 0, 0];
            return {
                meeting_id: m.id,
                title: m.title,
                started_at: m.started_at,
                screens_bytes: screens,
                screens_count: pictures,
                video_bytes: video,
                total_bytes: screens + video,
                saves_bytes: saves,
                recording: !!(live && live.id === m.id),
            };
        })
        .sort((x: any, y: any) => y.total_bytes - x.total_bytes);
    const sum = (k: string) => recordings.reduce((n: number, r: any) => n + r[k], 0);
    const o = {
        free_bytes: 21_400_000_000,
        screens_bytes: sum("screens_bytes"),
        screens_count: sum("screens_count"),
        video_bytes: sum("video_bytes"),
        models_bytes: 547_000_000,
        database_bytes: 10_500_000,
        leftover_bytes: spaceState.leftover,
        other_bytes: 1_200_000,
        shrink: { pictures: recordings.filter((r: any) => r.saves_bytes > 0).reduce((n: number, r: any) => n + r.screens_count, 0), saves_bytes: sum("saves_bytes") },
        recordings,
        screen_size: spaceState.screen_size,
        keep_screens_days: spaceState.keep,
    };
    return { ...o, total_bytes: o.screens_bytes + o.video_bytes + o.models_bytes + o.database_bytes + o.leftover_bytes + o.other_bytes };
}

/** One storage action on the mock library, with progress for "Make smaller". */
function spaceRun(meetingId: string | null, what: "smaller" | "video" | "screens" | "leftover" | "keep"): Promise<any> {
    spaceOverview();
    const ids = meetingId ? [meetingId] : [...spaceState.recs.keys()];
    let items = 0;
    let bytes = 0;
    if (what === "leftover") {
        bytes = spaceState.leftover;
        spaceState.leftover = 0;
    }
    const cutoff = Date.now() - spaceState.keep * 86_400_000;
    for (const id of ids) {
        const r = spaceState.recs.get(id);
        if (!r) continue;
        if (what === "smaller" && r[3] > 0) {
            items += r[1];
            bytes += r[3];
            r[0] -= r[3];
            r[3] = 0;
        } else if (what === "video") {
            bytes += r[2];
            r[2] = 0;
        } else if (what === "screens" || (what === "keep" && spaceState.keep > 0 && new Date(meetingById(id)?.started_at ?? Date.now()).getTime() < cutoff)) {
            items += r[1];
            bytes += r[0] + r[2];
            spaceState.recs.set(id, [0, 0, 0, 0]);
        }
    }
    const done = () => {
        emitEvent("space_changed", null);
        return { items, bytes };
    };
    if (what !== "smaller" || items === 0) return new Promise((resolve) => window.setTimeout(() => resolve(done()), 300));
    return new Promise((resolve) => {
        let n = 0;
        const step = Math.max(1, Math.round(items / 12));
        const tick = () => {
            n = Math.min(items, n + step);
            emitEvent("space_progress", { done: n, total: items, bytes: Math.round((bytes * n) / items) });
            if (n >= items) return void window.setTimeout(() => resolve(done()), 150);
            window.setTimeout(tick, 140);
        };
        window.setTimeout(tick, 200);
    });
}

/**
 * An answer the way the app gets it: a wait for the first words, then the
 * text so far as `chat_stream` events while it is "written", then the turn.
 * `?stream=slow` writes it slowly enough to look at; `?stream=hold` stops
 * halfway and never finishes (for a picture of an answer being written);
 * `?stream=off` sends no events, like a server that can't stream.
 */
function streamedAnswer<T extends { assistant: { content: string } }>(requestId: string | undefined, turn: T): Promise<T> {
    const how = new URLSearchParams(window.location.search).get("stream");
    const text = turn.assistant.content;
    if (!requestId || how === "off") return new Promise((resolve) => window.setTimeout(() => resolve(turn), 900));
    const words = text.split(/(?<=\s)/);
    const step = how === "slow" || how === "hold" ? 110 : 35;
    const stopAt = how === "hold" ? Math.ceil(words.length * 0.55) : words.length;
    return new Promise((resolve) => {
        let n = 0;
        const tick = () => {
            n += 1;
            emitEvent("chat_stream", { requestId, text: words.slice(0, n).join("").trimEnd() });
            if (n >= stopAt) {
                if (how !== "hold") window.setTimeout(() => resolve(turn), step);
                return;
            }
            window.setTimeout(tick, step);
        };
        window.setTimeout(tick, 600);
    });
}

function chatAnswer(threadId: string | null, scope: any, message: string) {
    const now = new Date().toISOString();
    let thread = chatThreads.find((t) => t.id === threadId);
    if (!thread) {
        thread = { id: `thread-${chatThreads.length + 1}`, title: message.slice(0, 60), scope: scope ?? { kind: "all" }, flag: null, created_at: now, updated_at: now };
        chatThreads.unshift(thread);
    }
    const acme = meetingById("m-acme-sync");
    const bio = meetingById("m-bio-membrane");
    const user = { id: `msg-${chatMessages.length + 1}`, thread_id: thread.id, role: "user", content: message, citations: [], scope_label: null, created_at: now };
    // Two canned answers: the BIO 101 exam, or (anything else) the Acme launch.
    // Citations quote the demo transcripts at their real times.
    const exam = /quiz|exam|test|bio/i.test(message);
    const assistant = {
        id: `msg-${chatMessages.length + 2}`,
        thread_id: thread.id,
        role: "assistant",
        content: exam
            ? "Dr. Reyes said two things will be tested. Name the four parts of the membrane and what each one does [1], and the sodium-potassium pump: three sodium out, two potassium in for every ATP [2]. The quiz on membranes is next Wednesday [3]."
            : "You decided to lock the plan names by Friday so billing can start [1], and to send team invites after the first project instead of during setup [2]. The new onboarding will be tested with five beta teams before it's built [3].",
        citations: exam
            ? [
                  { n: 1, meeting_id: "m-bio-membrane", title: bio?.title ?? "", timestamp_ms: ms("15:40"), excerpt: "This will be on the exam: name the four parts of the membrane and what each one does.", source: "transcript" },
                  { n: 2, meeting_id: "m-bio-membrane", title: bio?.title ?? "", timestamp_ms: ms("38:00"), excerpt: "The sodium-potassium pump moves three sodium ions out and two potassium ions in for every ATP.", source: "transcript" },
                  { n: 3, meeting_id: "m-bio-membrane", title: bio?.title ?? "", timestamp_ms: ms("47:30"), excerpt: "Quiz on membranes next Wednesday. See you Friday.", source: "transcript" },
              ]
            : [
                  { n: 1, meeting_id: "m-acme-sync", title: acme?.title ?? "", timestamp_ms: ms("3:30"), excerpt: "Let's do that. Plan names are locked by Friday.", source: "transcript" },
                  { n: 2, meeting_id: "m-acme-sync", title: acme?.title ?? "", timestamp_ms: ms("8:40"), excerpt: "Could we send the invites after the first project instead of during setup?", source: "transcript" },
                  { n: 3, meeting_id: "m-acme-sync", title: acme?.title ?? "", timestamp_ms: null, excerpt: "Test the new onboarding with five beta teams before building it", source: "notes" },
              ],
        scope_label: scopeLabel(scope),
        created_at: now,
    };
    chatMessages.push(user, assistant);
    return { thread, user, assistant };
}

// ── Search and topics from the demo data ─────────────────────────────

const topicKey = (label: string) => label.toLowerCase().replace(/[^a-z0-9]+/g, "-");

function topicsFor(meetingId: string): { key: string; label: string }[] {
    return (demoById.get(meetingId)?.notes?.key_topics ?? []).slice(0, 3).map((label) => ({ key: topicKey(label), label }));
}

function topicIndex() {
    const counts = new Map<string, { key: string; label: string; count: number }>();
    const by_meeting: Record<string, { key: string; label: string }[]> = {};
    for (const m of meetings) {
        const ts = topicsFor(m.id);
        by_meeting[m.id] = ts;
        for (const t of ts) {
            const c = counts.get(t.key) ?? { ...t, count: 0 };
            c.count += 1;
            counts.set(t.key, c);
        }
    }
    return { topics: [...counts.values()], by_meeting };
}

function searchRecordings(query: string) {
    const q = query.trim().toLowerCase();
    if (!q) return [];
    const hits: { meeting_id: string; kind: string; label: string; ms: number | null }[] = [];
    for (const m of meetings) {
        if (m.title.toLowerCase().includes(q)) hits.push({ meeting_id: m.id, kind: "title", label: m.title, ms: null });
        if (m.class_name?.toLowerCase().includes(q)) hits.push({ meeting_id: m.id, kind: "notebook", label: m.class_name, ms: null });
        for (const t of topicsFor(m.id)) {
            if (t.label.toLowerCase().includes(q)) hits.push({ meeting_id: m.id, kind: "topic", label: t.label, ms: null });
        }
        for (const l of demoById.get(m.id)?.lines ?? []) {
            if (l.text.toLowerCase().includes(q)) hits.push({ meeting_id: m.id, kind: "said", label: l.text, ms: ms(l.at) });
        }
    }
    return hits;
}

/** Install the mocked backend. Call before the app is imported. */
export function installMocks() {
    mockWindows("main");
    mockConvertFileSrc("macos");
    mockIPC((cmd, args) => {
        try {
            return handle(cmd, args as Args);
        } catch (e) {
            return Promise.reject(e);
        }
    });
    // Captured screens are served by the harness: hand the path straight back
    (window as any).__TAURI_INTERNALS__.convertFileSrc = (p: string) => p;
}

let pendingStart: { kind: Kind; prefill?: number; backdateSec?: number } | null = null;

/** start_recording: the Record sheet's plan, or (a tray start from
 *  window.__harness.startLive) the kind and prefill the script asked for. */
function startFromPlan(plan: any) {
    if (pendingStart) {
        const p = pendingStart;
        pendingStart = null;
        return startLive({ ...(plan ?? {}), recordingKind: p.kind }, { prefill: p.prefill, backdateSec: p.backdateSec });
    }
    return startLive(plan);
}

/** Controls for the capture script (window.__harness). */
export const harnessApi = {
    pace,
    emit: emitEvent,
    /** Start a recording as if from the tray (no Record sheet). The app's
     *  own handler calls start_recording; `prefill` lines are already there. */
    startLive(kind: Kind = "meeting", opts: { prefill?: number; backdateSec?: number; duration?: string } = {}) {
        pendingStart = { kind, ...opts };
        emitEvent("tray:start_recording", { duration: opts.duration ?? "60" });
    },
    /** The time-limit warning: five minutes left, as timed_recording.rs sends it. */
    warnLive() {
        if (!live) return;
        live.deadline = Date.now() + 5 * 60_000 - 1000;
        live.warned = true;
        emitEvent("timed-recording-changed", timedStatus());
        emitEvent("timed-recording-warning", timedStatus());
    },
    get liveId() {
        return live?.id ?? null;
    },
};

