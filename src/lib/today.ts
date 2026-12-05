// Today, Always on, Your day, Open at login and the recording notice: typed
// wrappers over src-tauri/src/commands/today.rs and commands/always_on.rs.
// Pure helpers and the types are in todayLogic.ts (docs/AUTO_RECORDING.md).
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import type {
    AlwaysOnView,
    DayNote,
    InstalledApp,
    KeepResult,
    LoginStatus,
    PlanItem,
    RecordOn,
    Rule,
    RuleInput,
    Screens,
    TodayView,
} from "./todayLogic";

/** Today's plan changed (no payload) */
export const TODAY_CHANGED_EVENT = "today_changed";
/** Always on changed state (no payload) */
export const ALWAYS_ON_CHANGED_EVENT = "always_on_changed";
/** The microphone's level while Always on listens (`{ level }`, 0 to 1) */
export const ALWAYS_ON_LEVEL_EVENT = "always_on_level";
/** A Your day was made or removed (`{ day }` or nothing) */
export const YOUR_DAY_CHANGED_EVENT = "your_day_changed";
/** Any recording started, from the window, the tray, Up next or Today */
export const RECORDING_STARTED_EVENT = "recording-started";
/** The tray's Always on needs the window: the notice, or why it couldn't start */
export const TRAY_ALWAYS_ON_EVENT = "tray:always_on";

export interface RecordingStarted {
    meetingId: string;
    startedBy: string | null;
    planItemId: string | null;
}

/** What can be changed on one of today's meetings. */
export interface ItemPatch {
    record?: boolean;
    /** Another device needs Today sync (paired, Pro): else `INVALID: record_on` / `PRO_REQUIRED:sync:` */
    record_on?: RecordOn;
    screens?: Screens;
    kind?: string;
    /** null or "" clears it */
    notebook?: string | null;
}

export const todayApi = {
    get: () => invoke<TodayView>("today_get"),
    /** The list was opened: read the calendar again and merge */
    refresh: () => invoke<TodayView>("today_refresh"),
    setItem: (id: string, patch: ItemPatch) => invoke<PlanItem>("today_set_item", { id, patch }),
    /** Plan today from my calendar; turning it on needs the Today notice accepted */
    setEnabled: (enabled: boolean, noticeAccepted: boolean) => invoke<TodayView>("today_set_enabled", { enabled, noticeAccepted }),
    rules: () => invoke<Rule[]>("today_rules_list"),
    addRule: (rule: RuleInput) => invoke<Rule>("today_rule_add", { rule }),
    deleteRule: (id: string) => invoke<void>("today_rule_delete", { id }),
    meetingApps: () => invoke<InstalledApp[]>("meeting_apps_installed"),
};

export const alwaysOnApi = {
    /** Turning it on needs the Always on notice accepted (now or before), the speech model and the microphone */
    set: (enabled: boolean, noticeAccepted: boolean) => invoke<AlwaysOnView>("always_on_set", { enabled, noticeAccepted }),
    status: () => invoke<AlwaysOnView>("always_on_status"),
    pause: () => invoke<AlwaysOnView>("always_on_pause"),
    /** Resume, and Try again after "Microphone unavailable" or "Couldn't save" */
    resume: () => invoke<AlwaysOnView>("always_on_resume"),
    /** "off" or "HH:MM-HH:MM" */
    setQuietHours: (value: string) => invoke<string>("quiet_hours_set", { value }),
    /** How many Always on recordings `value` would delete now */
    keepPreview: (value: string) => invoke<number>("always_on_keep_preview", { value }),
    setKeep: (value: string) => invoke<KeepResult>("always_on_keep_set", { value }),
    /** A recording was opened: the default Keep Always on for keeps it (local only) */
    opened: (meetingId: string) => invoke<void>("recording_opened", { meetingId }),
};

export const recordingNoticeApi = {
    get: () => invoke<string>("recording_notice_get"),
    set: (text: string) => invoke<string>("recording_notice_set", { text }),
};

export const loginItemApi = {
    status: () => invoke<LoginStatus>("login_item_status"),
    set: (enabled: boolean) => invoke<LoginStatus>("login_item_set", { enabled }),
};

export const yourDayApi = {
    get: (day: string) => invoke<DayNote | null>("your_day_get", { day }),
    make: (day: string) => invoke<DayNote>("your_day_make", { day }),
};

/** Listen to a backend event; returns the unlisten function (safe to call before it's set up). */
export function onEvent<T = unknown>(event: string, fn: (payload: T) => void): () => void {
    let off: (() => void) | undefined;
    let disposed = false;
    listen<T>(event, (e) => fn(e.payload))
        .then((u) => (disposed ? u() : (off = u)))
        .catch(() => {});
    return () => {
        disposed = true;
        off?.();
    };
}
