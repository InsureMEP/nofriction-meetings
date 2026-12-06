// noFriction - in-app navigation requests
//
// Any component can ask the shell to open Settings at a section (e.g. the
// "Set up AI" notices open Settings → AI), open Help, or focus the one
// search field, without prop drilling. The shell listens.

export type SettingsCategory = "general" | "recording" | "transcription" | "ai" | "sync" | "storage" | "subscription" | "about";

const OPEN_SETTINGS_EVENT = "nf:open-settings";

export function openSettings(category: SettingsCategory = "recording"): void {
    window.dispatchEvent(new CustomEvent<SettingsCategory>(OPEN_SETTINGS_EVENT, { detail: category }));
}

export function onOpenSettings(fn: (category: SettingsCategory) => void): () => void {
    const handler = (e: Event) => fn((e as CustomEvent<SettingsCategory>).detail ?? "recording");
    window.addEventListener(OPEN_SETTINGS_EVENT, handler);
    return () => window.removeEventListener(OPEN_SETTINGS_EVENT, handler);
}

// ── Help (one document: docs/USER_GUIDE.md) ─────────────────────────────

const OPEN_HELP_EVENT = "nf:open-help";

export function openHelp(): void {
    window.dispatchEvent(new Event(OPEN_HELP_EVENT));
}

export function onOpenHelp(fn: () => void): () => void {
    window.addEventListener(OPEN_HELP_EVENT, fn);
    return () => window.removeEventListener(OPEN_HELP_EVENT, fn);
}

// ── The one search field (⌘K) ───────────────────────────────────────────
//
// ⌘K and View → Search Recordings open Recordings and put the cursor in
// the search field at the top of the list. The field may not be mounted
// yet, so the request is kept until the view takes it.

const SEARCH_FOCUS_EVENT = "nf:focus-search";
let pendingSearchFocus = false;

export function requestSearchFocus(): void {
    pendingSearchFocus = true;
    window.dispatchEvent(new Event(SEARCH_FOCUS_EVENT));
}

/** Consume a pending focus request (true once). */
export function takeSearchFocus(): boolean {
    const r = pendingSearchFocus;
    pendingSearchFocus = false;
    return r;
}

export function onSearchFocus(fn: () => void): () => void {
    window.addEventListener(SEARCH_FOCUS_EVENT, fn);
    return () => window.removeEventListener(SEARCH_FOCUS_EVENT, fn);
}

// ── Export the open recording (File → Export Recording…, ⌘E) ──────────────

const EXPORT_EVENT = "nf:export-recording";
let pendingExport = false;

/** Ask the Recordings view to open Export… for the selected recording. */
export function requestExport(): void {
    pendingExport = true;
    window.dispatchEvent(new Event(EXPORT_EVENT));
}

/** Consume a pending export request (true once): the view may mount after it. */
export function takeExport(): boolean {
    const r = pendingExport;
    pendingExport = false;
    return r;
}

export function onExportRequest(fn: () => void): () => void {
    window.addEventListener(EXPORT_EVENT, fn);
    return () => window.removeEventListener(EXPORT_EVENT, fn);
}

// ── Open a recording at a moment ────────────────────────────────────────
//
// Chat's citation chips and search results open the recording in Rewind at
// the quoted time. The Recordings view may not be mounted when the request
// is made, so it is kept until the view takes it (`takeRecordingSeek`), and
// also announced for a view that is already open.

export interface RecordingSeekRequest {
    meetingId: string;
    ms: number;
    /** Makes each request new, so the same moment can be asked for again */
    n: number;
}

const SEEK_EVENT = "nf:open-recording-at";
let pendingSeek: RecordingSeekRequest | null = null;

export function requestRecordingSeek(meetingId: string, ms: number): void {
    pendingSeek = { meetingId, ms: Math.max(0, Math.round(ms)), n: Date.now() };
    window.dispatchEvent(new CustomEvent<RecordingSeekRequest>(SEEK_EVENT, { detail: pendingSeek }));
}

/** The pending request for `meetingId` (consumed), or null. */
export function takeRecordingSeek(meetingId: string | null): RecordingSeekRequest | null {
    if (!pendingSeek || !meetingId || pendingSeek.meetingId !== meetingId) return null;
    const r = pendingSeek;
    pendingSeek = null;
    return r;
}

export function onRecordingSeek(fn: (req: RecordingSeekRequest) => void): () => void {
    const handler = (e: Event) => {
        const d = (e as CustomEvent<RecordingSeekRequest>).detail;
        if (d) fn(d);
    };
    window.addEventListener(SEEK_EVENT, handler);
    return () => window.removeEventListener(SEEK_EVENT, handler);
}

// ── Open a recording on one of its views ────────────────────────────────
//
// After Stop the recording opens on Notes (the thing the user came for),
// and the notebook page opens a recording's Notes from one of its items.

export type RecordingViewName = "rewind" | "notes" | "links" | "review";

const VIEW_EVENT = "nf:open-recording-view";
let pendingView: { meetingId: string; view: RecordingViewName } | null = null;

export function requestRecordingView(meetingId: string, view: RecordingViewName): void {
    pendingView = { meetingId, view };
    window.dispatchEvent(new CustomEvent(VIEW_EVENT, { detail: pendingView }));
}

/** The pending view for `meetingId` (consumed), or null. */
export function takeRecordingView(meetingId: string | null): RecordingViewName | null {
    if (!pendingView || !meetingId || pendingView.meetingId !== meetingId) return null;
    const v = pendingView.view;
    pendingView = null;
    return v;
}

export function onRecordingView(fn: (meetingId: string, view: RecordingViewName) => void): () => void {
    const handler = (e: Event) => {
        const d = (e as CustomEvent<{ meetingId: string; view: RecordingViewName }>).detail;
        if (d) fn(d.meetingId, d.view);
    };
    window.addEventListener(VIEW_EVENT, handler);
    return () => window.removeEventListener(VIEW_EVENT, handler);
}

// ── Ask about a notebook ────────────────────────────────────────────────
//
// The notebook page's Ask opens Chat on a new chat scoped to that notebook.
// Chat isn't mounted when the request is made, so it is kept until taken.

const CHAT_NOTEBOOK_EVENT = "nf:chat-notebook";
let pendingChatNotebook: string | null = null;

export function requestChatAboutNotebook(notebook: string): void {
    pendingChatNotebook = notebook;
    window.dispatchEvent(new CustomEvent<string>(CHAT_NOTEBOOK_EVENT, { detail: notebook }));
}

/** The pending notebook (consumed), or null. */
export function takeChatNotebook(): string | null {
    const n = pendingChatNotebook;
    pendingChatNotebook = null;
    return n;
}

export function onChatAboutNotebook(fn: (notebook: string) => void): () => void {
    const handler = (e: Event) => {
        const d = (e as CustomEvent<string>).detail;
        if (d) fn(d);
    };
    window.addEventListener(CHAT_NOTEBOOK_EVENT, handler);
    return () => window.removeEventListener(CHAT_NOTEBOOK_EVENT, handler);
}

/** Key in localStorage that marks the first-run setup as done. */
export const SETUP_COMPLETE_KEY = "nofriction_setup_complete";

// ── Make lesson from a recording ────────────────────────────────────────
//
// Recordings → Make lesson on a Class recording opens Lessons, which makes
// the lesson from that recording (docs/LESSONS.md §12.3/§13). Lessons isn't
// mounted when the request is made, so it is kept until the view takes it.

export interface MakeLessonRequest {
    meetingId: string;
    /** Makes each request new, so the same recording can be asked for again */
    n: number;
}

const MAKE_LESSON_EVENT = "nf:make-lesson";
let pendingMakeLesson: MakeLessonRequest | null = null;

export function requestMakeLesson(meetingId: string): void {
    pendingMakeLesson = { meetingId, n: Date.now() };
    window.dispatchEvent(new CustomEvent<MakeLessonRequest>(MAKE_LESSON_EVENT, { detail: pendingMakeLesson }));
}

/** The pending request (consumed), or null. */
export function takeMakeLessonRequest(): MakeLessonRequest | null {
    const r = pendingMakeLesson;
    pendingMakeLesson = null;
    return r;
}

export function onMakeLessonRequest(fn: (req: MakeLessonRequest) => void): () => void {
    const handler = (e: Event) => {
        const d = (e as CustomEvent<MakeLessonRequest>).detail;
        if (d) fn(d);
    };
    window.addEventListener(MAKE_LESSON_EVENT, handler);
    return () => window.removeEventListener(MAKE_LESSON_EVENT, handler);
}

// ── Open a recording (Today's Recorded, a Your day link) ────────────────

const OPEN_RECORDING_EVENT = "nf:open-recording";

/** Open Recordings on this recording. */
export function openRecording(meetingId: string): void {
    window.dispatchEvent(new CustomEvent<string>(OPEN_RECORDING_EVENT, { detail: meetingId }));
}

export function onOpenRecording(fn: (meetingId: string) => void): () => void {
    const handler = (e: Event) => {
        const id = (e as CustomEvent<string>).detail;
        if (id) fn(id);
    };
    window.addEventListener(OPEN_RECORDING_EVENT, handler);
    return () => window.removeEventListener(OPEN_RECORDING_EVENT, handler);
}
